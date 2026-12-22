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
    }

    private(set) var phase = Phase.off
    /// What Scribe has heard since the last commit. Shown, never acted on.
    private(set) var partial = ""
    /// The newest session's number.
    private(set) var session = 0
    /// The last error Scribe reported in this session, kept until the session ends.
    private var failure: VoiceProblem?
    /// The open mic: a sentence doesn't end the session.
    private(set) var staysOpen = false
    /// Talk again was pressed in this session: what it commits was meant for Superdive. Not set by `idle`.
    private(set) var finishAsked = false

    /// How long the mic stays open with no words before it closes by itself, so a Talk pressed by accident doesn't keep
    /// streaming the room to ElevenLabs.
    static let idleTimeout: Duration = .seconds(10)

    /// The mic indicator. On while the session is open, including while its last words are being committed.
    var micLive: Bool { phase != .off }

    /// Talk: opens a session and returns its number. Nil while one is open. `staysOpen`: the open mic.
    mutating func open(staysOpen: Bool = false) -> Int? {
        guard phase == .off else { return nil }
        session += 1
        phase = .opening
        partial = ""
        failure = nil
        self.staysOpen = staysOpen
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
    /// mic also while words show, which go: speech on and on (a TV) would otherwise hold it open for good. A session still
    /// connecting or finishing ends by itself.
    mutating func idle(_ id: Int) -> Bool {
        guard id == session, phase == .live, staysOpen || partial.isEmpty else { return false }
        phase = .finishing
        partial = ""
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
        let showing = !partial.isEmpty
        let explicit = finishAsked
        if let sentence = receive(event, from: id) { return .sentence(sentence, explicit: explicit) }
        guard id == session, staysOpen, phase != .off, showing, partial.isEmpty else { return .nothing }
        return .wordsLost
    }

    /// One transcript event from session `id`. Returns the sentence to run, once, when Scribe commits one.
    mutating func receive(_ event: TranscriptEvent, from id: Int) -> String? {
        guard id == session, phase != .off else { return nil }
        switch event {
        case .partial(let text):
            partial = text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .committed(let text):
            let sentence = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // An empty commit is silence: keep listening for the sentence.
            guard !sentence.isEmpty else { return nil }
            if staysOpen, phase == .live {
                partial = ""
                return sentence
            }
            close()
            return sentence
        case .error(.insufficientAudioActivity, _):
            // Nothing was said: not a failure to show.
            break
        case .error(let kind, let detail):
            if staysOpen {
                // The open mic's socket went with it: the words it showed are lost. It carries on through anything but
                // a key or quota problem, which ends it and is what it ends with.
                partial = ""
                if kind.needsUser { failure = VoiceProblem(kind, detail: detail) }
            } else {
                failure = VoiceProblem(kind, detail: detail)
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
        let failure = self.failure
        close()
        if let error, !(error is CancellationError) { return .failed(VoiceProblem(error)) }
        return failure.map(Ending.failed) ?? .nothingHeard
    }

    private mutating func close() {
        phase = .off
        partial = ""
        failure = nil
    }
}

/// Why voice can't go on, in the app's words, and whether Setup is where to fix it.
struct VoiceProblem: Equatable, Sendable {
    var message: String
    /// A missing permission or key, or a key ElevenLabs refused: Setup opens.
    var needsSetup: Bool

    static let missingKey = VoiceProblem(message: "Add your ElevenLabs key, or download an on-device speech model, in Setup to use voice.", needsSetup: true)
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
