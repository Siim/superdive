import Foundation

/// Where the keyboard is: the app, the field in it and the caret, as far as the app tells.
public struct DictationSpot: Sendable, Equatable {
    public var pid: Int32
    /// Tells one field from another, nil when the app doesn't say.
    public var field: UInt?
    /// Where the caret is, or the selection starts, in UTF-16 units.
    public var caret: Int?
    /// Something is selected there, which typing would replace.
    public var selects: Bool
    public var isSecure: Bool
    /// In a terminal the caret is the cursor's place in all it has printed: output moves it, not only the user.
    public var isTerminal: Bool

    public init(pid: Int32, field: UInt? = nil, caret: Int? = nil, selects: Bool = false, isSecure: Bool = false,
                isTerminal: Bool = false) {
        self.pid = pid
        self.field = field
        self.caret = caret
        self.selects = selects
        self.isSecure = isSecure
        self.isTerminal = isTerminal
    }

    /// The same app and field, as far as both are known.
    public func isSameField(as other: DictationSpot) -> Bool {
        guard pid == other.pid else { return false }
        guard let field, let known = other.field else { return true }
        return field == known
    }

    /// Whether the user, who said a sentence at `said`, has gone elsewhere: to another app or field, or to a selection that
    /// wasn't there, which the sentence would replace. In a terminal typing goes to the shell's own line, whatever is
    /// selected.
    public func isElsewhere(than said: DictationSpot) -> Bool {
        guard isSameField(as: said) else { return true }
        return !isTerminal && selects && (!said.selects || caret != said.caret)
    }
}

/// Where the user was while each sentence of one dictation was said. A sentence is committed up to a second and a half
/// after its last word, and may wait for a model after that, so where the keyboard is by then says little about where the
/// words were meant for.
public struct DictationWhereabouts: Sendable {
    /// One sentence, as it was heard.
    public struct Sentence: Sendable, Equatable {
        /// When the one before it was committed, and it was.
        var after: ContinuousClock.Instant?
        var heardAt: ContinuousClock.Instant
        /// When the voice ended, nil when the microphone doesn't say.
        var voiceEnded: ContinuousClock.Instant?
    }

    private struct Look: Sendable {
        var askedAt: ContinuousClock.Instant
        /// When the answer came: no earlier than what it says was true.
        var seenAt: ContinuousClock.Instant
        var spot: DictationSpot
    }

    private static let keeps = 64
    private var looks: [Look] = []
    private var lastHeard: ContinuousClock.Instant?

    public init() {}

    public mutating func saw(_ spot: DictationSpot, askedAt: ContinuousClock.Instant, seenAt: ContinuousClock.Instant) {
        looks.append(Look(askedAt: askedAt, seenAt: seenAt, spot: spot))
        if looks.count > Self.keeps { looks.removeFirst() }
    }

    /// A sentence was committed at `heardAt`. Its spot is asked for later (`spot(of:)`): a look may still be under way.
    public mutating func sentence(heardAt: ContinuousClock.Instant, voiceEnded: ContinuousClock.Instant?) -> Sentence {
        defer { lastHeard = heardAt }
        return Sentence(after: lastHeard, heardAt: heardAt, voiceEnded: voiceEnded)
    }

    /// Where the user was as the sentence's last words were said: the last look before its voice ended, or the first look
    /// at it when it was too short for one. Without one of its own, the last look before it.
    public func spot(of sentence: Sentence) -> DictationSpot? {
        let before = looks.filter { $0.askedAt <= sentence.heardAt }
        let own = before.filter { look in sentence.after.map { look.askedAt > $0 } ?? true }
        guard let voiceEnded = sentence.voiceEnded else { return (own.last ?? before.last)?.spot }
        return (own.last { $0.seenAt <= voiceEnded } ?? own.first ?? before.last)?.spot
    }
}
