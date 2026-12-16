import Foundation

/// The route Jev picks for a request arriving shortly after a finished task.
public enum FollowUpRoute: String, Sendable, CaseIterable, Equatable {
    /// Listed first in Jev criteria so any model bias or uncertainty safely falls back to the Brain.
    case brain
    /// Strictly asks whether the last task sent, posted, published or submitted something.
    case sentStatus = "sent_status"
    /// Strictly asks to recall a recorded detail or outcome from the last task.
    case recallDetail = "recall_detail"
}

/// Jev's typed classification of a potential read-only follow-up question.
public struct FollowUpClassification: Sendable, Equatable {
    public var route: FollowUpRoute
    /// Probability of the chosen route.
    public var probability: Double
    /// Jev's confidence in the route answer.
    public var confidence: Double
    /// Companion Noul: probability the request asks the computer to do, edit, change or send anything.
    public var acts: Double?
    /// Agreed fact ID from forward and reversed `fact` choices, when both pick the same non-none fact.
    public var factID: String?
    /// Minimum probability across forward and reversed `fact` choices when they agree.
    public var factProbability: Double?
    public var usage: Usage
    public var latency: Duration

    public init(route: FollowUpRoute, probability: Double, confidence: Double, acts: Double? = nil,
                factID: String? = nil, factProbability: Double? = nil,
                usage: Usage = Usage(), latency: Duration = .zero) {
        self.route = route
        self.probability = probability
        self.confidence = confidence
        self.acts = acts
        self.factID = factID
        self.factProbability = factProbability
        self.usage = usage
        self.latency = latency
    }
}

/// One send, post, publish or submit step tracked by the Pilot's own ground-truth ledger.
public struct RecordedSendStep: Sendable, Equatable {
    public enum Status: String, Sendable, Equatable {
        /// The send action fired and its `doneWhen` verified on screen.
        case verified
        /// The send action fired (or landed partially on interruption) without screen verification.
        case fired
        /// A send step was planned or reached confirmation, then stopped or failed before firing.
        case blockedBeforeFiring
    }

    /// The step's own summary (e.g. "Click the Send button", "Press cmd+shift+d").
    public var stepSummary: String
    /// Short past-tense phrase naming the exact step (e.g. "clicked Send in Mail").
    public var pastPhrase: String
    /// Short noun phrase for uncertainty copy (e.g. "the Send click in Mail").
    public var nounPhrase: String
    /// Short gerund phrase for pre-fire stops (e.g. "clicking Send in Mail").
    public var gerundPhrase: String
    /// The app where the step targeted or acted, when known.
    public var app: String?
    public var status: Status

    public init(stepSummary: String, pastPhrase: String, nounPhrase: String, gerundPhrase: String,
                app: String? = nil, status: Status) {
        self.stepSummary = stepSummary
        self.pastPhrase = pastPhrase
        self.nounPhrase = nounPhrase
        self.gerundPhrase = gerundPhrase
        self.app = app
        self.status = status
    }
}

/// One structured fact recorded from a non-sensitive, non-stopped task for read-only detail recall.
public struct RecordedTaskFact: Sendable, Equatable {
    /// Short identifier used as a Jev Choice label ("f0", "f1", ...).
    public var id: String
    /// Verb describing how the fact came to be ("outcome", "replied", "used", "window", "opened", "typed", "picked", "clicked").
    public var did: String
    /// Field, control or attribute name ("Subject", "To", "Signature", "Reply", "Task status", "App", "Window").
    public var what: String
    /// Recorded value ("Late today", "anna@example.com", "Work", ...).
    public var value: String

    public init(id: String, did: String, what: String, value: String) {
        self.id = id
        self.did = did
        self.what = what
        self.value = value
    }

    /// Compact option description shown to Jev.
    public var optionDescription: String { "\(did) \(what): \(value)" }

    /// Clean human-readable answer shown to the user when Jev selects this fact.
    public var answerText: String {
        switch did {
        case "outcome", "replied":
            return value
        case "picked":
            return what.isEmpty ? "Picked \(value)." : "Picked \(value) (for \(what))."
        case "clicked":
            if what.isEmpty || value.lowercased() == what.lowercased() {
                return "Clicked \(value)."
            }
            return "Clicked \(value) (\(what))."
        case "opened":
            return "Opened \(value)."
        default:
            return what.isEmpty ? value : "\(what): \(value)"
        }
    }
}

/// Ground-truth record of a recently ended task kept by the Pilot for quick Jev follow-up answers.
///
/// Sensitive tasks stay bare (`sensitive == true`, empty facts/steps/ledger, nil app/window/reply) and are excluded
/// from quick Jev follow-ups. Stopped tasks keep no recallable facts, steps or reply, while still retaining the
/// ground-truth send ledger so `"is it sent?"` never lies after a Send step already fired.
public struct RecentTaskRecord: Sendable, Equatable {
    public static let maxFacts = 12

    public var request: String
    /// "done", "failed: <why>" or "stopped by the user" (bare for sensitive tasks).
    public var outcome: String
    public var stopped: Bool
    public var sensitive: Bool
    public var reply: String?
    public var app: String?
    public var window: String?
    /// Worked step summaries (empty for stopped or sensitive tasks).
    public var steps: [String]
    /// Structured recallable facts (empty for stopped or sensitive tasks).
    public var facts: [RecordedTaskFact]
    /// Ground-truth ledger of send, post, publish or submit steps (empty for sensitive tasks).
    public var sentSteps: [RecordedSendStep]
    /// Summary of an unclassified risky step (neither a known send nor a delete) that fired before stopping/failing.
    public var firedUnclassifiedRiskyStep: String?
    /// Seconds elapsed since the task ended when this record was snapshotted.
    public var secondsAgo: Int

    public init(request: String, outcome: String, stopped: Bool = false, sensitive: Bool = false,
                reply: String? = nil, app: String? = nil, window: String? = nil, steps: [String] = [],
                facts: [RecordedTaskFact] = [], sentSteps: [RecordedSendStep] = [],
                firedUnclassifiedRiskyStep: String? = nil, secondsAgo: Int = 0) {
        self.request = request
        self.outcome = outcome
        self.stopped = stopped
        self.sensitive = sensitive
        self.reply = reply
        self.app = app
        self.window = window
        self.steps = steps
        self.facts = facts
        self.sentSteps = sentSteps
        self.firedUnclassifiedRiskyStep = firedUnclassifiedRiskyStep
        self.secondsAgo = secondsAgo
    }

    /// The most recent send step that actually fired (verified or unverified), if any.
    public var firedSendStep: RecordedSendStep? {
        sentSteps.last { $0.status == .verified || $0.status == .fired }
    }

    /// The most recent send step that was stopped, declined or failed before firing, if any.
    public var blockedSendStep: RecordedSendStep? {
        sentSteps.last { $0.status == .blockedBeforeFiring }
    }

    /// Structured ledger summary included in Jev's `state.recent.sent`.
    public var sentLedgerSummary: String {
        guard !sensitive else { return "redacted" }
        if let fired = firedSendStep {
            switch fired.status {
            case .verified:
                return "sent and verified: \(fired.pastPhrase)"
            case .fired:
                if stopped { return "uncertain: \(fired.nounPhrase) fired before stopping" }
                if outcome.hasPrefix("failed") { return "uncertain: \(fired.nounPhrase) fired before failing" }
                return "sent: \(fired.pastPhrase)"
            case .blockedBeforeFiring:
                break
            }
        }
        if let risky = firedUnclassifiedRiskyStep, stopped || outcome.hasPrefix("failed") {
            return "uncertain: \(risky) fired before ending"
        }
        if let blocked = blockedSendStep {
            return "not sent: stopped before \(blocked.gerundPhrase)"
        }
        return "not sent: no send step ran"
    }

    /// Ground-truth answer for `"is it sent?"` built strictly from Superdive's recorded step ledger.
    /// Never returns a bare yes/no, and never answers "no" if a send step already fired before stopping.
    public func sentStatusAnswer() -> String? {
        guard !sensitive else { return nil }
        if let fired = firedSendStep {
            switch fired.status {
            case .verified:
                return stopped
                    ? "Yes — \(fired.pastPhrase) before you stopped."
                    : "Yes — \(fired.pastPhrase)."
            case .fired:
                if stopped {
                    return "Uncertain — \(fired.nounPhrase) fired before you stopped, so it may have been sent."
                }
                if outcome.hasPrefix("failed") {
                    return "Uncertain — \(fired.nounPhrase) fired, but the screen never confirmed it, so it may have been sent."
                }
                return "Yes — \(fired.pastPhrase)."
            case .blockedBeforeFiring:
                break
            }
        }
        if let risky = firedUnclassifiedRiskyStep, stopped || outcome.hasPrefix("failed") {
            return "Uncertain — \(risky) fired before the task ended, so something may have been sent."
        }
        if let blocked = blockedSendStep {
            if stopped {
                return "No — stopped before \(blocked.gerundPhrase); nothing was sent."
            }
            return "No — did not finish before \(blocked.gerundPhrase); nothing was sent."
        }
        let whereIn = app.flatMap { $0.isEmpty ? nil : " in \($0)" } ?? ""
        if stopped {
            return "No — stopped before any send step ran\(whereIn); nothing was sent."
        }
        if outcome.hasPrefix("failed") {
            return "No — failed before any send step ran\(whereIn); nothing was sent."
        }
        return "No — no send step ran\(whereIn); it was not sent."
    }
}

/// Resolves a Jev follow-up classification into a zero-action answer, or nil to fall back to the Brain.
public enum FollowUpAnswerer {
    public static func resolve(_ classification: FollowUpClassification, for recent: RecentTaskRecord,
                               settings: PilotSettings = PilotSettings()) -> String? {
        guard !recent.sensitive else { return nil }
        guard classification.probability >= settings.followUpThreshold else { return nil }
        guard let acts = classification.acts, acts < settings.followUpActsVeto else { return nil }
        switch classification.route {
        case .brain:
            return nil
        case .sentStatus:
            return recent.sentStatusAnswer()
        case .recallDetail:
            guard !recent.stopped else { return nil }
            guard let factID = classification.factID,
                  (classification.factProbability ?? 0) >= settings.followUpFactThreshold,
                  let fact = recent.facts.first(where: { $0.id == factID }) else { return nil }
            return fact.answerText
        }
    }
}
