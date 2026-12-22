import Foundation
import enum SuperdiveCore.ScribeErrorKind
import enum SuperdiveCore.SuperdiveError
import enum SuperdiveCore.TranscriptEvent

/// The Talk shortcut's listening session (#13), as a pure state machine. The app drives `Ears`; this decides what the
/// mic indicator and the strip show, and what each transcript event means.
///
/// - The mic is live from Talk until a sentence is committed, Stop, the session ends, or nothing has been heard for
///   `idleTimeout` (`idle`, which ends it as Talk again would). Talk again keeps it live while the words still in
///   flight are committed (Ears waits for them for at most its flush timeout).
/// - Only a committed sentence becomes a request. Push to talk: one per session, and the mic closes with it. The open mic
///   (`staysOpen`): every sentence, and the mic stays live until it is muted, the screen locks, or nothing was said to
///   Superdive for a minute. Partials are shown, never run.
/// - Push to talk with the Talk key held down (`hold`): nothing ends the request but letting go. What is committed at a
///   pause to think is kept and shown, and handed over in one piece with the rest (`letGo`).
/// - Nothing the user pressed a key to say goes without a word. A request with a part missing never runs, held or not: the
///   connection went, no answer came, or it was taken for the computer's own sound. What was heard goes back to the user
///   (`Ending.unsent`), and so do the words of a dictation (`Heard.missed`).
/// - Every session has a number. Events from an older one (stopped, or replaced by a newer Talk) are ignored.
struct ListenState: Equatable {
    enum Phase: Equatable {
        case off
        /// The mic is opening and Scribe connecting. Words said now are buffered, not lost.
        case opening
        case live
        /// Talk was pressed again: the words in flight are being committed.
        case finishing
    }

    /// What to do once `Ears.listen` has returned.
    enum Opened: Equatable {
        case listen
        /// Talk was pressed again while connecting: commit what was buffered, then stop.
        case finish
        /// The session was stopped or replaced meanwhile. Ears ends it; its events are ignored.
        case close
    }

    /// How a session ended without a sentence.
    enum Ending: Equatable {
        case nothingHeard
        case failed(VoiceProblem)
        /// All of a held request was in before the mic closed: it runs now.
        case heard(String, explicit: Bool)
        /// Part of what was to be sent is missing: what was heard, and why not the rest.
        case unsent(String, VoiceProblem)
    }

    /// What one transcript event means (`take`).
    enum Heard: Equatable {
        case nothing
        /// A committed sentence to run. `explicit`: Talk again (or the meter's "Stop listening and send") committed it,
        /// so it was said to Superdive whoever else may have heard it.
        case sentence(String, explicit: Bool)
        /// The open mic's words showing went without a commit: dropped as the computer's own audio, or lost with their
        /// socket. Nothing will become of them (a plan made ahead for them can go).
        case wordsLost
        /// Dictate: no text will come for these words, nor for what was said with them and never showed (they are empty if
        /// none did), and why, where that is known. The dictation goes on.
        case missed(String, VoiceProblem?)
        /// Push to talk, after a tap: part of the request is missing, so it won't run and nothing more is waited for.
        case cut
    }

    private(set) var phase = Phase.off
    /// What Scribe has heard since the last commit.
    private var saying = ""
    /// What was committed while the Talk key was held, and the words of a part that is missing.
    private var kept = ""
    /// Part of the request is missing: it won't run, so nothing is made ready for it either.
    private(set) var missing = false
    /// The words of this sentence so far, or of the whole request while Talk is held. Shown, never acted on.
    var partial: String { VoiceRouting.join(kept, saying) }
    /// The Talk key is held down, or was until what was said is sent: only letting it go ends the request.
    private(set) var held = false
    /// The newest session's number.
    private(set) var session = 0
    /// The first error Scribe reported in this session: why something is missing, if anything is.
    private var failure: VoiceProblem?
    /// The open mic, and Dictate: a sentence doesn't end the session.
    private(set) var staysOpen = false
    /// The user pressed a key to say what is said now: push to talk and Dictate. The open mic hears the room.
    private var isAsked = true
    /// Talk again was pressed in this session: what it commits was meant for Superdive. Not set by `idle`.
    private(set) var finishAsked = false

    /// How long the mic stays open with no words before it closes by itself, so a Talk pressed by accident doesn't keep
    /// streaming the room to ElevenLabs.
    static let idleTimeout: Duration = .seconds(10)

    /// The mic indicator. On while the session is open, including while its last words are being committed.
    var micLive: Bool { phase != .off }

    /// Talk: opens a session and returns its number. Nil while one is open. `staysOpen`: the open mic, or with `asked`
    /// Dictate.
    mutating func open(staysOpen: Bool = false, asked: Bool = false) -> Int? {
        guard phase == .off else { return nil }
        session += 1
        phase = .opening
        saying = ""
        kept = ""
        missing = false
        held = false
        failure = nil
        self.staysOpen = staysOpen
        isAsked = asked || !staysOpen
        finishAsked = false
        return session
    }

    /// `Ears.listen` returned for session `id`.
    mutating func opened(_ id: Int) -> Opened {
        guard id == session else { return .close }
        switch phase {
        case .opening:
            phase = .live
            return .listen
        case .finishing: return .finish
        case .off, .live: return .close
        }
    }

    /// Push to talk's Talk key is held down in the session just opened.
    mutating func hold() {
        guard phase != .off, !staysOpen else { return }
        held = true
    }

    /// The Talk key came up without sending: it was a tap. Returns whether something was committed meanwhile, which is the
    /// request then (`finish`), or is missing, which ends it.
    mutating func letGo() -> Bool {
        held = false
        return phase == .live && (!kept.isEmpty || missing)
    }

    /// Talk again: stop once the words in flight are committed. Returns whether to flush now; while connecting,
    /// `opened` says `.finish` instead.
    mutating func finish() -> Bool {
        switch phase {
        case .live:
            phase = .finishing
            finishAsked = true
            return true
        case .opening:
            phase = .finishing
            finishAsked = true
            return false
        case .off, .finishing:
            return false
        }
    }

    /// Nothing has been heard in session `id` for `idleTimeout` (push to talk), or nothing said to Superdive for
    /// `VoiceRouting.openMicIdle` (the open mic). Returns whether to end it now, flushing as Talk again does (with no
    /// words, it ends quietly). Push to talk only with no words showing: words being said are Scribe's to commit. The open
    /// mic also while words show, which go: speech on and on (a TV) would otherwise hold it open for good. Dictated words
    /// that still show are the user's to have back. A session still connecting or finishing ends by itself.
    mutating func idle(_ id: Int) -> Bool {
        guard id == session, phase == .live, !held, staysOpen || partial.isEmpty else { return false }
        phase = .finishing
        if !isAsked { saying = "" }
        return true
    }

    /// Stop: closes the session and forgets what was heard. Returns whether one was open.
    mutating func drop() -> Bool {
        guard phase != .off else { return false }
        close()
        return true
    }

    /// One transcript event from session `id`: a sentence to run (once, when Scribe commits one), the open mic's words
    /// lost, or nothing.
    mutating func take(_ event: TranscriptEvent, from id: Int) -> Heard {
        let showing = partial
        let explicit = finishAsked
        if let sentence = receive(event, from: id) { return .sentence(sentence, explicit: explicit) }
        guard id == session, phase != .off else { return .nothing }
        guard staysOpen else { return missing && !held && phase == .live ? .cut : .nothing }
        if case .missed(let kind) = event { return .missed(showing, kind.map { VoiceProblem($0, detail: "") }) }
        return !showing.isEmpty && partial.isEmpty ? .wordsLost : .nothing
    }

    /// One transcript event from session `id`. Returns the sentence to run, once, when Scribe commits one.
    mutating func receive(_ event: TranscriptEvent, from id: Int) -> String? {
        guard id == session, phase != .off else { return nil }
        switch event {
        case .partial(let text):
            saying = text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .echo(let words):
            saying = ""
            if !staysOpen {
                miss(words.trimmingCharacters(in: .whitespacesAndNewlines))
                if failure?.needsSetup != true { failure = .echo }
            }
        case .missed(let kind):
            let words = saying
            saying = ""
            if !staysOpen {
                miss(words)
                failure = failure ?? kind.map { VoiceProblem($0, detail: "") }
            }
        case .committedPart(let text):
            let part = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !part.isEmpty else { return nil }
            // After a tap, Scribe's first end of turn is the end, whatever is said next.
            if !staysOpen, !held, phase == .live { return receive(.committed(text), from: id) }
            saying = ""
            if staysOpen { return part }
            kept = VoiceRouting.join(kept, part)
        case .committed(let text):
            let sentence = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // An empty commit is silence: keep listening for the sentence. As the mic closes, all there is has been kept.
            guard !sentence.isEmpty || (phase == .finishing && saying.isEmpty && !kept.isEmpty && !missing) else { return nil }
            if staysOpen, phase == .live {
                saying = ""
                return sentence
            }
            // Held: more may come. Or a part of it is missing, and the rest alone may say something else.
            if (held && phase == .live) || missing {
                kept = VoiceRouting.join(kept, sentence)
                saying = ""
                return nil
            }
            let request = VoiceRouting.join(kept, sentence)
            close()
            return request
        case .error(let kind, _) where kind.isNothingToCommit:
            // Nothing was said, or let go right after a pause that Scribe took for the end: all of it is in already. What is
            // missing all the same, `Ears` says, and words still showing are.
            break
        case .error(let kind, let detail):
            if staysOpen {
                // The open mic's socket went with it: the words it showed are lost. It carries on through anything but
                // a key or quota problem, which ends it and is what it ends with. Dictated words wait for `.missed`.
                if !isAsked { saying = "" }
                if kind.needsUser { failure = VoiceProblem(kind, detail: detail) }
            } else {
                // No reason not to run it: only if something is missing, it is why.
                if failure == nil || kind.needsUser { failure = VoiceProblem(kind, detail: detail) }
                if kind == .connection, !saying.isEmpty {
                    miss(saying)
                    saying = ""
                }
            }
        case .started, .committedWords, .warning, .turn:
            break
        }
        return nil
    }

    /// Session `id`'s transcript ended, or `Ears.listen` threw `error`. Nil when the session had already given its
    /// sentence, was stopped or was replaced; otherwise how it ended.
    mutating func ended(_ id: Int, error: (any Error)? = nil) -> Ending? {
        guard id == session, phase != .off else { return nil }
        let thrown = error.flatMap { $0 is CancellationError ? nil : VoiceProblem($0) }
        // What the open mic heard by itself isn't the user's to have back.
        let words = finishAsked || isAsked ? partial : ""
        // Words still showing were never committed. With the key still down, the user wasn't done.
        let isCut = missing || !saying.isEmpty || (held && phase == .live)
        let why = thrown ?? failure
        let isUnheard = missing
        close()
        if words.isEmpty { return (why ?? (isUnheard ? .unheard : nil)).map(Ending.failed) ?? .nothingHeard }
        guard thrown == nil, !isCut else { return .unsent(words, why ?? .cutOff) }
        return .heard(words, explicit: finishAsked)
    }

    /// Part of the request is missing, of which these words were heard.
    private mutating func miss(_ words: String) {
        kept = VoiceRouting.join(kept, words)
        missing = true
    }

    private mutating func close() {
        phase = .off
        saying = ""
        kept = ""
        missing = false
        held = false
        failure = nil
    }
}

/// Why voice can't go on, in the app's words, and whether Setup is where to fix it.
struct VoiceProblem: Equatable, Sendable {
    var message: String
    /// A missing permission or key, or a key ElevenLabs refused: Setup opens.
    var needsSetup: Bool

    static let missingKey = VoiceProblem(message: "Add your ElevenLabs key, or download an on-device speech model, in Setup to use voice.", needsSetup: true)
    static let cutOff = VoiceProblem(message: "The end of that wasn't heard.", needsSetup: false)
    static let unheard = VoiceProblem(message: "That wasn't heard. Say it again.", needsSetup: false)
    static let echo = VoiceProblem(message: "Some of that sounded like the computer's own sound, so nothing was done.", needsSetup: false)
    static let rejectedKey = VoiceProblem(message: "ElevenLabs rejected your key. Replace it in Setup.", needsSetup: true)

    init(message: String, needsSetup: Bool) {
        self.message = message
        self.needsSetup = needsSetup
    }

    /// From what `Ears` throws.
    init(_ error: any Error) {
        switch error as? SuperdiveError {
        case .permission("Microphone")?:
            self.init(message: "Superdive needs the Microphone to hear you. Allow it in Setup.", needsSetup: true)
        case .permission(let name)?:
            self.init(message: "Superdive needs \(name) to hear the computer. Allow it in Setup.", needsSetup: true)
        case .missingKey?:
            self = .missingKey
        case let error? where error == ScribeErrorKind.auth.userError():
            self = .rejectedKey
        case .scribe(let message)?:
            self.init(message: message, needsSetup: false)
        case let other?:
            self.init(message: other.description, needsSetup: false)
        case nil:
            self.init(message: "Voice stopped: \(error.localizedDescription)", needsSetup: false)
        }
    }

    /// From an error Scribe reports during a session.
    init(_ kind: ScribeErrorKind, detail: String) {
        if kind == .auth {
            self = .rejectedKey
        } else {
            self.init(kind.userError(detail: detail))
        }
    }
}
