import Foundation

/// What the microphone is open for: when a stretch of speech ends, and whose words count.
public enum ListenPurpose: Sendable, Equatable {
    /// The open mic: it hears the room, and commits as soon as a sentence looks finished (`TurnCommitTracker`), which makes
    /// it fast. A sentence cut at a pause to think is carried on by the next one.
    case openMic
    /// Push to talk: one request. Its first commit ends it, so nothing is committed early: Scribe's own end of turn or its
    /// silence does it, or the user.
    case request
    /// Dictate: text, sentence by sentence.
    case dictation

    public var commitsEarly: Bool { self != .request }
    /// The user pressed a key to say it.
    public var isAsked: Bool { self != .openMic }
}

/// When the open mic commits a segment itself instead of waiting for Scribe's server VAD silence: adaptive tiered
/// deadlines driven by Scribe v3 Live's `turn_probability`, complete-command recognition, and the local voice-activity
/// gate's silence duration (always safely above `SpeechGate.stopDebounce = 250 ms`).
///
/// Tiers (earliest qualifying deadline wins):
/// 1. Spoken control (`"stop"`, `"wait"`, `"resume"`): `silentSince + silence` (360 ms).
/// 2. High-confidence (`turn_probability >= 0.86`): `max(veryHighSince + 150 ms, silentSince + 300 ms)`.
/// 3. Standard confident (`turn_probability >= 0.80`): `max(highSince + 220 ms, silentSince + 360 ms)`.
/// 4. Complete short command (shortcuts, scrolls, voice-reply toggles, T3 quick commands, or `isCompleteCommand`):
///    `silentSince + 380 ms` once `turn_probability >= 0.65`, or `silentSince + 520 ms` even without turn prob.
/// 5. Plateau fallback (`turn_probability >= 0.55`, non-dangling clause): `silentSince + 750 ms`.
/// Pure; times come in.
public struct TurnCommitTracker: Sendable, Equatable {
    public var threshold: Double = 0.80
    public var hold: Duration = .milliseconds(220)
    public var silence: Duration = .milliseconds(360)

    public var highConfidenceThreshold: Double = 0.86
    public var highConfidenceHold: Duration = .milliseconds(150)
    public var highConfidenceSilence: Duration = .milliseconds(300)

    public var plateauThreshold: Double = 0.55
    public var plateauSilence: Duration = .milliseconds(750)

    public var completeCommandThreshold: Double = 0.65
    public var completeCommandSilence: Duration = .milliseconds(380)
    public var completeCommandNoTurnSilence: Duration = .milliseconds(520)

    /// Optional caller predicate marking a partial as a complete command eligible for the fast tier
    /// (in addition to `looksLikeCompleteShortCommand(_:)`). Excluded from `Equatable`.
    public var isCompleteCommand: (@Sendable (String) -> Bool)? = nil

    private var text = ""
    private var highSince: ContinuousClock.Instant?
    private var veryHighSince: ContinuousClock.Instant?
    private var lastProbability: Double?
    private var speaking = false
    private var silentSince: ContinuousClock.Instant?
    /// The words already committed by this tracker, so the same segment is committed once.
    private var committedText: String?

    public init() {}

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.threshold == rhs.threshold
            && lhs.hold == rhs.hold
            && lhs.silence == rhs.silence
            && lhs.highConfidenceThreshold == rhs.highConfidenceThreshold
            && lhs.highConfidenceHold == rhs.highConfidenceHold
            && lhs.highConfidenceSilence == rhs.highConfidenceSilence
            && lhs.plateauThreshold == rhs.plateauThreshold
            && lhs.plateauSilence == rhs.plateauSilence
            && lhs.completeCommandThreshold == rhs.completeCommandThreshold
            && lhs.completeCommandSilence == rhs.completeCommandSilence
            && lhs.completeCommandNoTurnSilence == rhs.completeCommandNoTurnSilence
            && lhs.text == rhs.text
            && lhs.highSince == rhs.highSince
            && lhs.veryHighSince == rhs.veryHighSince
            && lhs.lastProbability == rhs.lastProbability
            && lhs.speaking == rhs.speaking
            && lhs.silentSince == rhs.silentSince
            && lhs.committedText == rhs.committedText
    }

    /// A partial transcript. New words restart the hold; an empty partial clears it.
    public mutating func partial(_ words: String) {
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != text else { return }
        text = trimmed
        highSince = nil
        veryHighSince = nil
        lastProbability = nil
    }

    /// The `turn_probability` that came with the last partial.
    public mutating func turn(_ probability: Double, at now: ContinuousClock.Instant) {
        guard !text.isEmpty else {
            highSince = nil
            veryHighSince = nil
            lastProbability = nil
            return
        }
        lastProbability = probability
        if probability >= threshold {
            if highSince == nil { highSince = now }
        } else {
            highSince = nil
        }
        if probability >= highConfidenceThreshold {
            if veryHighSince == nil { veryHighSince = now }
        } else {
            veryHighSince = nil
        }
    }

    /// The local gate heard speech start: any commit waiting is off until it stops again.
    public mutating func speechStarted() {
        speaking = true
        silentSince = nil
    }

    /// The local gate's last speech frame ended at `at`.
    public mutating func speechStopped(at: ContinuousClock.Instant) {
        speaking = false
        silentSince = at
    }

    /// Scribe committed the segment (on its own or because this asked): the next one starts fresh.
    public mutating func committed() {
        text = ""
        highSince = nil
        veryHighSince = nil
        lastProbability = nil
        committedText = nil
    }

    /// Pure deterministic check for complete short commands (universal shortcuts, scroll directions,
    /// voice-reply toggles, quick non-freeform T3 commands, clear drawings, and explicit key chords).
    public static func looksLikeCompleteShortCommand(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if Grammar.isFastCommand(trimmed) { return true }
        if VoiceReplyCommand.parse(trimmed) != nil { return true }
        if let t3 = T3CodeVoiceCommand.parse(trimmed) {
            switch t3 {
            case .listThreads, .interruptThread, .threadStatus:
                return true
            case .sendToThread, .createThread, .openThread:
                return false
            }
        }
        return false
    }

    /// Trailing words that signal an obviously unfinished clause ("Email John at", "Stop the", "Open Safari and")
    /// so the plateau fallback tier never cuts the speaker mid-thought.
    private static let unfinishedTrailingWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "then",
        "at", "to", "in", "on", "for", "with", "of", "from", "into", "by", "about",
        "my", "your", "our", "their", "his", "her", "its",
        "ja", "ning", "või", "et", "kui", "siis",
    ]

    private static func endsWithUnfinishedWord(_ text: String) -> Bool {
        let normalized = Grammar.normalize(text)
        guard !normalized.isEmpty else { return true }
        let lastToken: Substring
        if let lastSpace = normalized.lastIndex(of: " ") {
            lastToken = normalized[normalized.index(after: lastSpace)...]
        } else {
            lastToken = normalized[...]
        }
        return unfinishedTrailingWords.contains(String(lastToken))
    }

    /// When a commit is due, nil while it can't be (no confident partial, or the user is talking).
    public var deadline: ContinuousClock.Instant? {
        guard let silentSince, !speaking, !text.isEmpty, committedText != text else { return nil }
        // "Stop" or "wait" never gets a confident turn (it peaks near 0.6): commit on local silence alone.
        if SpokenControl.parse(text) != nil { return silentSince + silence }

        var earliest: ContinuousClock.Instant?
        func consider(_ candidate: ContinuousClock.Instant) {
            if let current = earliest {
                if candidate < current { earliest = candidate }
            } else {
                earliest = candidate
            }
        }

        if let veryHighSince, (lastProbability ?? 0) >= highConfidenceThreshold {
            consider(max(veryHighSince + highConfidenceHold, silentSince + highConfidenceSilence))
        }
        if let highSince, (lastProbability ?? 0) >= threshold {
            consider(max(highSince + hold, silentSince + silence))
        }
        // Fallback tiers apply only when the confident turn tiers above are not already active,
        // preventing a stale `silentSince` from a prior segment from undercutting a fresh turn's hold.
        if earliest == nil {
            if Self.looksLikeCompleteShortCommand(text) || (isCompleteCommand?(text) ?? false) {
                if let prob = lastProbability {
                    if prob >= completeCommandThreshold {
                        consider(silentSince + completeCommandSilence)
                    } else if prob >= plateauThreshold {
                        consider(silentSince + completeCommandNoTurnSilence)
                    }
                } else {
                    consider(silentSince + completeCommandNoTurnSilence)
                }
            }
            if let prob = lastProbability, prob >= plateauThreshold, !Self.endsWithUnfinishedWord(text) {
                consider(silentSince + plateauSilence)
            }
        }
        return earliest
    }

    /// True once per segment, when the commit is due at `now`.
    public mutating func fire(at now: ContinuousClock.Instant) -> Bool {
        guard let deadline, now >= deadline else { return false }
        committedText = text
        return true
    }
}
