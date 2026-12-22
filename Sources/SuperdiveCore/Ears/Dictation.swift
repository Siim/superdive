import Foundation

/// The text field dictation types into. Implemented in SuperdiveMac (`DictatingField`).
public protocol DictationTyping: Sendable {
    /// Whether typing would go into a password field.
    func isSecure() async -> Bool
    /// Where the user is typing now, nil when nothing is known.
    func spot() async -> DictationSpot?
    /// Puts text that went into no field on the clipboard, for the user to paste.
    func keep(_ text: String) async
    /// Types `text` where the caret is. `continues`: it follows a sentence of the same dictation.
    func type(_ text: String, continues: Bool) async -> DictationInsertion
    /// Types a line break or two, never a Return key, which sends in a chat.
    func breakLine(_ text: String) async -> DictationInsertion
    /// Whether `piece` still stands right before the caret, exactly.
    func standing(of piece: DictatedPiece) async -> DictationStanding
    /// Replaces `piece` with `text` ("" takes it away), only when it still stands right before the caret, exactly.
    func replace(_ piece: DictatedPiece, with text: String) async -> DictationReplacement
}

public enum DictationInsertion: Sendable, Equatable {
    case inserted(DictatedPiece, appName: String?)
    /// No app read the text (no text field had the focus): it is on the clipboard, so it isn't lost.
    case notTaken(text: String)
    case blockedSecureInput
    /// In a terminal a line break could run what stands there.
    case noLineBreaks
    case empty
}

public enum DictationStanding: Sendable, Equatable {
    case stands
    /// The user typed, clicked or changed it since.
    case changed
    /// The app doesn't say what is in the field, or doesn't let it be selected.
    case unreadable
    case secure
}

public enum DictationReplacement: Sendable, Equatable {
    /// With what stands there now.
    case replaced(DictatedPiece)
    case refused(DictationStanding)
}

/// What became of one sentence said while dictating.
public enum DictationResult: Sendable, Equatable {
    /// `asSpoken`: it should have been translated, and why it wasn't.
    case typed(appName: String?, asSpoken: DictationMiss?)
    case notTaken(text: String)
    /// The user has gone elsewhere since they said it, so it wasn't typed there. Empty for a line break.
    case elsewhere(text: String)
    case secure
    /// Removed these words.
    case tookBack(String)
    /// Undid a change.
    case putBack
    /// `undoable`: the new text is known to stand there, so "scratch that" can undo it.
    case rewrote(undoable: Bool)
    case nothingToChange
    case refused(DictationStanding)
    /// No model changed it, so it stands as it was.
    case missed(DictationMiss)
    case tooLong
    case noLineBreaks
    /// Nothing to type, or Stop came first.
    case nothing

    /// What the HUD says, nil when the text itself shows it.
    public var notice: String? {
        switch self {
        case .typed(_, .tooSlow?): "Typed as spoken: the translation took too long."
        case .typed(_, .failed?): "Typed as spoken: the translation didn't come."
        case .notTaken(let text): text.isEmpty ? "No text field took that." : nil
        case .elsewhere(let text): text.isEmpty ? "You went elsewhere, so no new line was typed." : nil
        case .typed(_, nil), .nothing: nil
        case .secure, .refused(.secure): "Didn't dictate into password field"
        case .tookBack(let words): Self.removed(words)
        case .putBack: "Your words are back as they were."
        case .rewrote(let undoable): undoable ? "Done. Say “scratch that” to undo it." : "Done."
        case .nothingToChange: "Nothing dictated here to change."
        case .refused(.unreadable): "This app doesn't let Superdive check that text, so nothing changed."
        case .refused: "What you dictated isn't right before the cursor any more, so nothing changed."
        case .missed(.tooSlow): "That took too long, so nothing changed."
        case .missed(.failed): "The Brain didn't answer, so nothing changed."
        case .tooLong: "That's too much text to change at once, so nothing changed."
        case .noLineBreaks: "A new line could run a command in a terminal, so none was typed."
        }
    }

    private static func removed(_ words: String) -> String {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return "Removed the new line." }
        return "Removed “\(words.count > 40 ? words.prefix(39) + "…" : words)”"
    }
}

/// Why a model gave no text.
public enum DictationMiss: Sendable, Equatable {
    case tooSlow, failed
}

/// Dictation into the user's text field: types what is said, sentence by sentence, or changes what it typed.
///
/// - One sentence at a time, in order: the caller waits for one before giving the next.
/// - With "Type in" off, a sentence goes straight in and no model hears of it. With it on, each is translated first, and
///   the spoken words go in instead when that fails or isn't done `Limits.typeIn` after they were heard.
/// - A sentence goes in only where it was said (`said`). Once the user has gone to another app or field, or selected
///   something, it isn't typed there but kept for them to paste; one that had to wait, also when only the caret moved. In a
///   terminal only the app and the field count: what a program prints moves the caret.
/// - An edit touches only text typed here, only while it stands right before the caret, exactly (`DictationTyping`). That
///   is looked at before a model is asked, and again right before anything is replaced. Otherwise nothing changes.
/// - What was typed is remembered (in memory only) for `memory` after the last dictation, so "scratch that" also works
///   after pressing Dictate again.
public actor Dictation {
    public struct Options: Sendable, Equatable {
        /// Translate into this language (`DictationLanguage.code`) before typing; nil types what is said.
        public var typeIn: String?
        public var vocabulary: Vocabulary

        public init(typeIn: String? = nil, vocabulary: Vocabulary = Vocabulary()) {
            self.typeIn = typeIn
            self.vocabulary = vocabulary
        }
    }

    public struct Limits: Sendable {
        /// From a sentence being heard to it being typed as spoken instead, however many wait.
        public var typeIn: Duration
        public var edit: Duration
        public var memory: Duration

        public init(typeIn: Duration = .seconds(3), edit: Duration = .seconds(12), memory: Duration = .seconds(120)) {
            self.typeIn = typeIn
            self.edit = edit
            self.memory = memory
        }
    }

    private enum Answer: Sendable {
        case text(String)
        case missed(DictationMiss)
    }

    private let field: any DictationTyping
    private let makeRewriter: @Sendable () async -> (any DictationRewriting)?
    private let limits: Limits
    private var ledger = DictationLedger()
    private var rewriter: Task<(any DictationRewriting)?, Never>?
    /// Between `begin` and `finish`: only then does a model get ready.
    private var active = false
    /// Bumped by Stop: an answer that comes after it changes nothing.
    private var generation = 0
    private var forgetting: Task<Void, Never>?
    /// Where the last thing typed or changed here left the caret: the next sentence may well have been said before that.
    private var left: DictationSpot?
    /// A sentence older than this as its turn comes had to wait for the one before it.
    private static let waited: Duration = .milliseconds(500)

    public init(field: any DictationTyping, limits: Limits = Limits(),
                rewriter: @escaping @Sendable () async -> (any DictationRewriting)?) {
        self.field = field
        self.limits = limits
        makeRewriter = rewriter
    }

    // MARK: Its life

    /// Dictate was pressed.
    public func begin() {
        forgetting?.cancel()
        forgetting = nil
        active = true
        ledger.begin()
    }

    /// An edit or a translation is on its way: the model gets ready.
    public func warmUp() async {
        if active { await readyRewriter()?.warmUp() }
    }

    /// The dictation is over and its last sentence done.
    public func finish() async {
        active = false
        forgetting?.cancel()
        let memory = limits.memory
        forgetting = Task { [weak self] in
            try? await Task.sleep(for: memory)
            guard !Task.isCancelled else { return }
            await self?.forget()
        }
        await letRewriterGo()
    }

    /// Stop: a sentence or an edit still waiting for a model is dropped.
    public func stop() async {
        generation += 1
        await finish()
    }

    /// Forgets what was typed (also: the screen locked).
    public func forget() { ledger.forget() }

    /// How many pieces it could still take back.
    var remembered: Int { ledger.items.count }

    /// Where the user is typing now, to be told again as `said` with the sentence they are saying.
    public func spot() async -> DictationSpot? { await field.spot() }

    /// Whether what was said at `said` was meant for a password field: then it goes nowhere else, not even on the clipboard.
    public func isSecret(at said: DictationSpot?) async -> Bool {
        if let said { return said.isSecure }
        return await field.isSecure()
    }

    /// Text that went into no field: on the clipboard, for the user to paste.
    public func keep(_ text: String) async { await field.keep(text) }

    // MARK: One sentence

    /// `heardAt`: when it was said, which the time for its translation counts from. `said`: where, nil when that isn't
    /// known. `working`: what to show while a model is asked, nil when that is over.
    public func take(_ command: DictationCommand, heardAt: ContinuousClock.Instant = .now, options: Options,
                     said: DictationSpot? = nil,
                     working: @Sendable (String?) async -> Void = { _ in }) async -> DictationResult {
        switch command {
        case .words(let words):
            return await type(words, heardAt: heardAt, options: options, said: said, working: working)
        case .lineBreak(let paragraph):
            if await isElsewhere(than: said, heardAt: heardAt) { return .elsewhere(text: "") }
            return await record(await field.breakLine(paragraph ? "\n\n" : "\n"), asSpoken: nil)
        case .takeBack:
            return await takeBack()
        case .rewrite(let change):
            return await rewrite(change, options: options, working: working)
        case .setting:
            return .nothing // the app's, not the text field's
        }
    }

    private func type(_ words: String, heardAt: ContinuousClock.Instant, options: Options, said: DictationSpot?,
                      working: @Sendable (String?) async -> Void) async -> DictationResult {
        // What is said into a password field goes nowhere else: not to another field, the clipboard or a model.
        if said?.isSecure == true { return .secure }
        guard let language = options.typeIn else {
            return await put(words, said: said, heardAt: heardAt)
        }
        if await field.isSecure() { return .secure }
        let started = generation
        let change = DictationRewrite.Change.typeIn(language)
        await working(change.working)
        let answer = await ask(DictationRewrite(change: change, text: words, before: ledger.tail(DictationRewrite.maxBefore),
                                                spelling: options.vocabulary.words),
                               within: limits.typeIn - heardAt.duration(to: .now))
        await working(nil)
        guard started == generation else { return .nothing }
        switch answer {
        case .text(let text):
            return await put(options.vocabulary.fix(text), said: said, heardAt: heardAt, translated: true)
        case .missed(let why):
            return await put(words, said: said, heardAt: heardAt, translated: true, asSpoken: why)
        }
    }

    /// Types `text`, unless the user has gone elsewhere since they said it.
    private func put(_ text: String, said: DictationSpot?, heardAt: ContinuousClock.Instant, translated: Bool = false,
                     asSpoken: DictationMiss? = nil) async -> DictationResult {
        if await isElsewhere(than: said, heardAt: heardAt, waited: translated) { return .elsewhere(text: text) }
        // The first words in another field follow nothing there.
        let now = await field.spot(), left = left
        let follows = now.flatMap { now in left.map(now.isSameField(as:)) } ?? true
        return await record(await field.type(text, continues: ledger.continues && follows), asSpoken: asSpoken)
    }

    /// Whether the user isn't where they said it any more. `waited`: a model had it in between, as after a sentence before
    /// it that took long; then the caret counts too, but for where typing here has put it. Said a moment ago, a caret that
    /// moved is only the user's next keys.
    private func isElsewhere(than said: DictationSpot?, heardAt: ContinuousClock.Instant, waited: Bool = false) async -> Bool {
        guard let said, let now = await field.spot() else { return false }
        if now.isElsewhere(than: said) { return true }
        guard !now.isTerminal, waited || heardAt.duration(to: .now) > Self.waited,
              let caret = now.caret, let before = said.caret else { return false }
        if caret == before { return false }
        // Not by its process: a field in Safari belongs to the page's, the keyboard to Safari.
        if let end = ledger.last?.piece.end, end.field == now.field, end.location == caret { return false }
        return left.map { !$0.isSameField(as: now) || $0.caret != caret } ?? true
    }

    private func record(_ insertion: DictationInsertion, asSpoken: DictationMiss?) async -> DictationResult {
        switch insertion {
        case .inserted(let piece, let appName):
            ledger.typed(piece)
            left = await field.spot()
            return .typed(appName: appName, asSpoken: asSpoken)
        case .notTaken(let text): return .notTaken(text: text)
        case .blockedSecureInput: return .secure
        case .noLineBreaks: return .noLineBreaks
        case .empty: return .nothing
        }
    }

    private func takeBack() async -> DictationResult {
        guard let last = ledger.last else { return .nothingToChange }
        switch await field.replace(last.piece, with: last.was.map(\.piece.text).joined()) {
        case .refused(let why): return .refused(why)
        case .replaced:
            ledger.tookBack()
            left = await field.spot()
            return last.was.isEmpty ? .tookBack(last.piece.text) : .putBack
        }
    }

    private func rewrite(_ change: DictationRewrite.Change, options: Options,
                         working: @Sendable (String?) async -> Void) async -> DictationResult {
        guard let (piece, count) = ledger.it else { return .nothingToChange }
        // The space in front and a line break at the end stay as they are.
        let lead = piece.text.prefix(while: \.isWhitespace)
        let body = piece.text.dropFirst(lead.count)
        let trail = String(body.reversed().prefix(while: \.isWhitespace).reversed())
        let text = String(body.dropLast(trail.count))
        guard !text.isEmpty else { return .nothingToChange }
        guard text.count <= DictationRewrite.maxCharacters else { return .tooLong }
        // Nobody waits for, and no model gets, text that can't be replaced anyway.
        let standing = await field.standing(of: piece)
        guard standing == .stands else { return .refused(standing) }
        let started = generation
        await working(change.working)
        let answer = await ask(DictationRewrite(change: change, text: text, spelling: options.vocabulary.words), within: limits.edit)
        await working(nil)
        guard started == generation else { return .nothing }
        switch answer {
        case .missed(let why): return .missed(why)
        case .text(let changed):
            switch await field.replace(piece, with: lead + options.vocabulary.fix(changed) + trail) {
            case .refused(let why): return .refused(why)
            case .replaced(let new):
                ledger.rewrote(count, as: new)
                left = await field.spot()
                return .rewrote(undoable: new.place != nil)
            }
        }
    }

    // MARK: The model

    private func ask(_ request: DictationRewrite, within limit: Duration) async -> Answer {
        guard limit > .zero else { return .missed(.tooSlow) }
        let answer = await Bounded.value(within: limit) { [weak self] () -> Answer in
            guard let rewriter = await self?.readyRewriter(), let text = try? await rewriter.rewrite(request) else {
                return .missed(.failed)
            }
            return .text(text)
        }
        return answer ?? .missed(.tooSlow)
    }

    private func readyRewriter() async -> (any DictationRewriting)? {
        if let rewriter { return await rewriter.value }
        let make = makeRewriter
        let task = Task { await make() }
        rewriter = task
        return await task.value
    }

    private func letRewriterGo() async {
        let going = rewriter
        rewriter = nil
        await going?.value?.close()
    }
}
