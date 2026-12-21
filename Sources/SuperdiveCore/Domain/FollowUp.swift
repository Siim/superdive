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
    /// Unambiguous read-only sent-status queries (EN + ET) that can be answered in <1 ms directly from
    /// `RecentTaskRecord.sentStatusAnswer()` with zero Jev call.
    private static let fastSentStatusPhrases: Set<String> = [
        "is it sent", "is it sent yet", "is that sent", "is that sent yet",
        "did it send", "did it send yet", "did that send", "did that send yet",
        "did you send it", "did you send that", "did you send it yet",
        "did you send the email", "did you send the message",
        "was it sent", "was it sent yet", "was that sent", "was that sent yet",
        "was the email sent", "was that email sent", "was the message sent",
        "has it been sent", "has it been sent yet", "has that been sent",
        "has it sent", "has it sent yet",
        "did it go through", "did that go through", "did it go out",
        "has it gone out", "has it gone out yet",
        // Estonian
        "kas see saadeti", "kas see saadeti ära", "kas see on saadetud",
        "kas see läks ära", "kas see läks teele",
        "kas saatsid ära", "kas saatsid selle ära",
        "kas sa saatsid ära", "kas sa saatsid selle ära",
        "kas saatsid kirja ära", "kas saatsid sõnumi ära",
    ]

    private static let followUpLeadingWords: Set<String> = [
        "is", "isn't", "was", "wasn't", "did", "didn't", "has", "hasn't", "have", "haven't",
        "what", "what's", "who", "who's", "where", "where's", "which", "how", "how's",
        "can", "could", "tell", "repeat", "read", "show",
        // Estonian
        "kas", "mis", "kes", "kus", "kuidas",
    ]

    private static let followUpRecallCues: Set<String> = [
        "sent", "posted", "published", "submitted",
        "wrote", "typed", "said",
        "subject", "recipient", "address", "addressed", "reply", "replied",
        // Estonian
        "saadetud", "saadeti", "saatsid", "kirjutasid", "teema", "vastus",
    ]

    private static let followUpAddressFillers: [String] = [
        "hey superdive, ", "hey superdive ", "superdive, ", "superdive ",
        "please, ", "please ", "ok, ", "ok ", "okay, ", "okay ",
        "palun, ", "palun ", "okei, ", "okei ", "kuule, ", "kuule ",
    ]

    /// True when `request` is an unambiguous read-only sent-status question (`"is it sent?"`, `"did it send?"`,
    /// `"did you send it?"`, `"was it sent?"`, `"has it been sent?"`, `"kas see saadeti?"`, `"kas saatsid ära?"`)
    /// with no second clause, condition, or deep-thinking prefix, so Pilot can answer directly from the ground-truth
    /// ledger in <1 ms with zero Jev call.
    public static func fastSentStatusQuery(_ request: String) -> Bool {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Reject multi-clause utterances like "is it sent? if not, send it".
        if let questionIdx = trimmed.firstIndex(of: "?") {
            let afterQuestion = trimmed[trimmed.index(after: questionIdx)...]
            if afterQuestion.contains(where: { !$0.isWhitespace && $0 != "?" && $0 != "!" && $0 != "." }) {
                return false
            }
        }
        let lowerRaw = trimmed.lowercased()
        if lowerRaw.hasPrefix("think hard") || lowerRaw.hasPrefix("think carefully") || lowerRaw.hasPrefix("carefully:")
            || lowerRaw.hasPrefix("carefully,") || lowerRaw.hasPrefix("carefully ") {
            return false
        }
        let normalized = Grammar.normalize(trimmed)
        guard !normalized.isEmpty, !Grammar.isCompound(normalized) else { return false }
        return fastSentStatusPhrases.contains(normalized)
    }

    /// Fast (<1 ms) heuristic identifying utterances that might be a read-only follow-up question to the previous task,
    /// so ordinary imperative commands (`"search YouTube for jazz"`, `"write an email to Anna"`) skip the serial
    /// `quickFollowUp` Jev HTTP round-trip.
    public static func mightBeFollowUp(_ request: String) -> Bool {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("?") { return true }

        var lower = trimmed.replacingOccurrences(of: "\u{2019}", with: "'").lowercased()
        var stripped = true
        while stripped {
            stripped = false
            for filler in followUpAddressFillers where lower.hasPrefix(filler) {
                lower = String(lower.dropFirst(filler.count)).trimmingCharacters(in: .whitespaces)
                stripped = true
                break
            }
        }
        let tokens = lower.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
        guard let first = tokens.first else { return false }
        if followUpLeadingWords.contains(first) { return true }
        return tokens.contains(where: followUpRecallCues.contains)
    }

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
