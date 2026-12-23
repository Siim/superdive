import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

/// A text field as dictation sees it: what is in it, where the caret is, and what the app says about them.
private final class FakeTextField: DictationTyping {
    struct State {
        var text = ""
        var caret = 0
        var field: UInt = 1
        var secure = false
        /// The app doesn't say what is in the field.
        var unreadable = false
        var takes = true
        var terminal = false
        var typed: [String] = []
        var looks = 0
        var pid: Int32 = 7
        /// What the user has selected after the caret.
        var selected = 0
        var kept: [String] = []
    }

    let state = Mutex(State())

    var text: String { state.withLock { $0.text } }
    var typed: [String] { state.withLock { $0.typed } }
    func change(_ body: @Sendable (inout State) -> Void) { state.withLock { body(&$0) } }

    /// The user types `text` at the end.
    func userTypes(_ text: String) {
        state.withLock { $0.text += text; $0.caret = $0.text.utf16.count }
    }

    func isSecure() async -> Bool { state.withLock { $0.secure } }

    func spot() async -> DictationSpot? { here }
    var here: DictationSpot {
        state.withLock { state in
            DictationSpot(pid: state.pid, field: state.unreadable ? nil : state.field, caret: state.unreadable ? nil : state.caret,
                          selects: state.selected > 0, isSecure: state.secure, isTerminal: state.terminal)
        }
    }

    func keep(_ text: String) async { state.withLock { $0.kept.append(text) } }

    func type(_ text: String, continues: Bool) async -> DictationInsertion {
        state.withLock { state in
            guard !state.secure else { return .blockedSecureInput }
            guard state.takes else { return .notTaken(text: text) }
            let piece = (continues ? " " : "") + text
            let place = Self.put(piece, over: NSRange(location: state.caret, length: state.selected), in: &state)
            state.selected = 0
            state.typed.append(piece)
            return .inserted(DictatedPiece(text: piece, place: place), appName: "Notes")
        }
    }

    func breakLine(_ text: String) async -> DictationInsertion {
        state.withLock { state in
            guard !state.terminal else { return .noLineBreaks }
            return .inserted(DictatedPiece(text: text, place: Self.put(text, over: NSRange(location: state.caret, length: 0), in: &state)),
                             appName: "Notes")
        }
    }

    func standing(of piece: DictatedPiece) async -> DictationStanding {
        state.withLock { state in
            state.looks += 1
            return Self.standing(of: piece, in: state)
        }
    }

    func replace(_ piece: DictatedPiece, with text: String) async -> DictationReplacement {
        state.withLock { state in
            let standing = Self.standing(of: piece, in: state)
            guard standing == .stands, let start = piece.place?.location else { return .refused(standing) }
            let place = Self.put(text, over: NSRange(location: start, length: piece.text.utf16.count), in: &state)
            return .replaced(DictatedPiece(text: text, place: place))
        }
    }

    private static func standing(of piece: DictatedPiece, in state: State) -> DictationStanding {
        if state.secure { return .secure }
        if state.unreadable || piece.place == nil { return .unreadable }
        return piece.stands(in: state.text, caret: DictationPlace(pid: 7, field: state.field, location: state.caret)) ? .stands : .changed
    }

    private static func put(_ text: String, over range: NSRange, in state: inout State) -> DictationPlace? {
        state.text = (state.text as NSString).replacingCharacters(in: range, with: text)
        state.caret = range.location + text.utf16.count
        return state.unreadable ? nil : DictationPlace(pid: 7, field: state.field, location: range.location)
    }
}

/// A model that answers from a script.
private final class FakeRewriter: DictationRewriting {
    struct Failure: Error {}
    struct State {
        var requests: [DictationRewrite] = []
        var warmUps = 0
        var closes = 0
    }

    let state = Mutex(State())
    private let answer: @Sendable (DictationRewrite) async throws -> String

    init(_ answer: @escaping @Sendable (DictationRewrite) async throws -> String) { self.answer = answer }

    var requests: [DictationRewrite] { state.withLock { $0.requests } }
    var closes: Int { state.withLock { $0.closes } }

    func warmUp() async { state.withLock { $0.warmUps += 1 } }
    func rewrite(_ request: DictationRewrite) async throws -> String {
        state.withLock { $0.requests.append(request) }
        return try await answer(request)
    }
    func close() async { state.withLock { $0.closes += 1 } }
}

@Suite struct DictationTests {
    private let english = Dictation.Options(typeIn: "en")
    private let asSpoken = Dictation.Options()

    private func make(limits: Dictation.Limits = .init(typeIn: .seconds(30), edit: .seconds(30)),
                      answer: @escaping @Sendable (DictationRewrite) async throws -> String = { _ in throw FakeRewriter.Failure() })
        async -> (dictation: Dictation, field: FakeTextField, model: FakeRewriter) {
        let field = FakeTextField(), model = FakeRewriter(answer)
        let dictation = Dictation(field: field, limits: limits) { model }
        await dictation.begin()
        return (dictation, field, model)
    }

    // MARK: Typing

    @Test func sentencesGoInAsTheyAreSaidAndNoModelHearsOfThem() async {
        let (dictation, field, model) = await make()
        #expect(await dictation.take(.words("Hello."), options: asSpoken) == .typed(appName: "Notes", asSpoken: nil))
        _ = await dictation.take(.words("How are you?"), options: asSpoken)
        #expect(field.text == "Hello. How are you?")
        await dictation.finish()
        #expect(model.requests.isEmpty)
        #expect(model.closes == 0, "no model was even made ready")
        #expect(field.state.withLock { $0.looks } == 0, "nothing more is asked of the app than before")
    }

    @Test func lineBreaksNeedNoModelAndNoSpaceFollowsThem() async {
        let (dictation, field, model) = await make()
        _ = await dictation.take(.words("Dear Anna,"), options: asSpoken)
        _ = await dictation.take(.lineBreak(paragraph: true), options: asSpoken)
        _ = await dictation.take(.words("See you."), options: asSpoken)
        #expect(field.text == "Dear Anna,\n\nSee you.")
        #expect(await dictation.take(.takeBack, options: asSpoken) == .tookBack("See you."))
        #expect(await dictation.take(.takeBack, options: asSpoken).notice == "Removed the new line.")
        #expect(field.text == "Dear Anna,")
        #expect(model.requests.isEmpty)
        field.change { $0.terminal = true }
        #expect(await dictation.take(.lineBreak(paragraph: false), options: asSpoken) == .noLineBreaks)
    }

    // MARK: Taking back

    @Test func scratchThatRemovesTheLastPieceThenTheOneBefore() async {
        let (dictation, field, _) = await make()
        field.userTypes("Mine: ")
        for words in ["One.", "Two.", "Three."] { _ = await dictation.take(.words(words), options: asSpoken) }
        #expect(field.text == "Mine: One. Two. Three.")
        #expect(await dictation.take(.takeBack, options: asSpoken) == .tookBack(" Three."))
        #expect(await dictation.take(.takeBack, options: asSpoken) == .tookBack(" Two."))
        _ = await dictation.take(.words("Four."), options: asSpoken)
        #expect(field.text == "Mine: One. Four.")
        _ = await dictation.take(.takeBack, options: asSpoken)
        _ = await dictation.take(.takeBack, options: asSpoken)
        #expect(field.text == "Mine: ", "the user's own text is never touched")
        #expect(await dictation.take(.takeBack, options: asSpoken) == .nothingToChange)
        #expect(field.text == "Mine: ")
    }

    @Test func nothingChangesOnceTheUserTypedClickedOrWentElsewhere() async {
        let changes: [@Sendable (inout FakeTextField.State) -> Void] = [
            { $0.text += "!"; $0.caret += 1 }, // typed on
            { $0.caret = 2 }, // clicked elsewhere
            { $0.field = 2 }, // another field that holds the same text
            { $0.text = "Yes. Yes. Yes."; $0.caret = 14 }, // the same words, but not the ones dictated
        ]
        for change in changes {
            let (dictation, field, model) = await make { _ in "No." }
            _ = await dictation.take(.words("Yes."), options: asSpoken)
            field.change(change)
            let before = field.text
            #expect(await dictation.take(.takeBack, options: asSpoken) == .refused(.changed))
            #expect(await dictation.take(.rewrite(.shorter), options: asSpoken) == .refused(.changed))
            #expect(field.text == before)
            #expect(model.requests.isEmpty, "and no model gets the text")
        }
    }

    @Test func anAppThatHidesItsTextIsLeftAloneAndSaidSo() async {
        let (dictation, field, model) = await make { _ in "Hi." }
        field.change { $0.unreadable = true }
        _ = await dictation.take(.words("Hello."), options: asSpoken)
        let result = await dictation.take(.takeBack, options: asSpoken)
        #expect(result == .refused(.unreadable))
        #expect(result.notice?.contains("nothing changed") == true)
        #expect(await dictation.take(.rewrite(.shorter), options: asSpoken) == .refused(.unreadable))
        #expect(field.text == "Hello.")
        #expect(model.requests.isEmpty)
    }

    /// Hold ⌥D, say it, let go; hold it again and say "scratch that".
    @Test func pressingDictateAgainStillTakesBackTheLastWords() async {
        let (dictation, field, _) = await make()
        _ = await dictation.take(.words("One."), options: asSpoken)
        await dictation.finish()
        await dictation.begin()
        #expect(await dictation.take(.takeBack, options: asSpoken) == .tookBack("One."))
        #expect(field.text == "")
    }

    @Test func whatWasTypedIsForgottenAfterAWhile() async {
        let (dictation, field, _) = await make(limits: .init(memory: .milliseconds(20)))
        _ = await dictation.take(.words("One."), options: asSpoken)
        #expect(await dictation.remembered == 1)
        await dictation.finish()
        let deadline = ContinuousClock.now + Starved.patience
        while await dictation.remembered > 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        await dictation.begin()
        #expect(await dictation.take(.takeBack, options: asSpoken) == .nothingToChange)
        #expect(field.text == "One.")
    }

    // MARK: Changing

    @Test func aChangeIsForEverythingDictatedThatStandsTogether() async {
        let (dictation, field, model) = await make { _ in "All of it." }
        field.userTypes("Mine:")
        for words in ["One.", "Two."] { _ = await dictation.take(.words(words), options: asSpoken) }
        // `continues` is false for the first one, so it stands right after the user's own text.
        #expect(field.text == "Mine:One. Two.")
        let shown = Mutex<[String?]>([])
        let result = await dictation.take(.rewrite(.shorter), options: asSpoken) { working in shown.withLock { $0.append(working) } }
        #expect(result == .rewrote(undoable: true))
        #expect(shown.withLock { $0 } == ["Making it shorter…", nil])
        #expect(model.requests.map(\.text) == ["One. Two."])
        #expect(field.text == "Mine:All of it.")
        // Another change starts from there; taking back undoes one change at a time, then the pieces.
        _ = await dictation.take(.rewrite(.friendlier), options: asSpoken)
        #expect(await dictation.take(.takeBack, options: asSpoken) == .putBack)
        #expect(await dictation.take(.takeBack, options: asSpoken) == .putBack)
        #expect(field.text == "Mine:One. Two.")
        #expect(await dictation.take(.takeBack, options: asSpoken) == .tookBack(" Two."))
        #expect(field.text == "Mine:One.")
    }

    @Test func aChangeKeepsTheSpaceInFrontAndTheNamesRight() async {
        let (dictation, field, model) = await make { _ in "Ask super scribe." }
        field.userTypes("So")
        field.change { $0.typed = [] }
        let options = Dictation.Options(vocabulary: Vocabulary("Superscribe"))
        _ = await dictation.take(.lineBreak(paragraph: false), options: options)
        _ = await dictation.take(.words("Please ask Superscribe."), options: options)
        _ = await dictation.take(.lineBreak(paragraph: false), options: options)
        _ = await dictation.take(.rewrite(.shorter), options: options)
        #expect(field.text == "So\nAsk Superscribe.\n")
        #expect(model.requests.first?.spelling == ["Superscribe"])
    }

    @Test func aChangeInANewDictationWithNothingSaidIsForTheLastOne() async {
        let (dictation, field, model) = await make { "\($0.text.count)" }
        _ = await dictation.take(.words("First dictation."), options: asSpoken)
        await dictation.begin()
        _ = await dictation.take(.words("Second."), options: asSpoken)
        await dictation.begin()
        _ = await dictation.take(.rewrite(.shorter), options: asSpoken)
        #expect(model.requests.map(\.text) == ["Second."])
        #expect(field.text == "First dictation.7")
    }

    @Test func aFailedSlowOrStrangeAnswerLeavesTheTextAsItWas() async {
        let failing = await make()
        let slow = await make(limits: .init(edit: .milliseconds(50))) { _ in
            try await Task.sleep(for: .seconds(60))
            return "late"
        }
        for (run, result) in [(failing, DictationResult.missed(.failed)), (slow, .missed(.tooSlow))] {
            _ = await run.dictation.take(.words("Keep me."), options: asSpoken)
            #expect(await run.dictation.take(.rewrite(.shorter), options: asSpoken) == result)
            #expect(run.field.text == "Keep me.")
            #expect(await run.dictation.take(.takeBack, options: asSpoken) == .tookBack("Keep me."), "and it can still be taken back")
        }
    }

    /// The user types while the model thinks: the answer finds other text before the caret and goes nowhere.
    @Test func typingWhileTheModelThinksKeepsBoth() async {
        let field = FakeTextField()
        let model = FakeRewriter { _ in field.userTypes(" me too"); return "Short." }
        let dictation = Dictation(field: field) { model }
        await dictation.begin()
        _ = await dictation.take(.words("A long sentence."), options: asSpoken)
        #expect(await dictation.take(.rewrite(.shorter), options: asSpoken) == .refused(.changed))
        #expect(field.text == "A long sentence. me too")
    }

    @Test func stopDropsAChangeUnderWay() async {
        let started = AsyncStream.makeStream(of: Void.self), stopped = AsyncStream.makeStream(of: Void.self)
        let (dictation, field, _) = await make { _ in
            started.continuation.finish()
            for await _ in stopped.stream {}
            return "Changed."
        }
        _ = await dictation.take(.words("As it was."), options: asSpoken)
        async let result = dictation.take(.rewrite(.shorter), options: asSpoken)
        for await _ in started.stream {}
        await dictation.stop()
        stopped.continuation.finish()
        #expect(await result == .nothing)
        #expect(field.text == "As it was.")
    }

    @Test func tooMuchTextIsLeftAlone() async {
        let (dictation, field, model) = await make { _ in "Short." }
        let long = String(repeating: "word ", count: 600) + "end."
        _ = await dictation.take(.words(long), options: asSpoken)
        #expect(await dictation.take(.rewrite(.shorter), options: asSpoken) == .tooLong)
        #expect(field.text == long)
        #expect(model.requests.isEmpty)
    }

    // MARK: Type in

    @Test func eachSentenceIsTranslatedInOrderWithWhatCameBefore() async {
        let (dictation, field, model) = await make { request in
            // The first is the slowest: the order still holds.
            if request.text == "Tere." { try await Task.sleep(for: .milliseconds(60)) }
            return ["Tere.": "Hello.", "Ta tuleb homme.": "She is coming tomorrow."][request.text] ?? "?"
        }
        #expect(await dictation.take(.words("Tere."), options: english) == .typed(appName: "Notes", asSpoken: nil))
        _ = await dictation.take(.words("Ta tuleb homme."), options: english)
        #expect(field.text == "Hello. She is coming tomorrow.")
        #expect(model.requests.map(\.change) == [.typeIn("en"), .typeIn("en")])
        #expect(model.requests.map(\.before) == ["", "Hello."])
        await dictation.finish()
        #expect(model.closes == 1)
    }

    @Test func theSpokenWordsGoInWhenTheTranslationFailsOrIsLate() async {
        let failing = await make()
        #expect(await failing.dictation.take(.words("Tere."), options: english) == .typed(appName: "Notes", asSpoken: .failed))
        #expect(failing.field.text == "Tere.")

        let slow = await make(limits: .init(typeIn: .milliseconds(50))) { _ in
            try await Task.sleep(for: .seconds(60))
            return "late"
        }
        #expect(await slow.dictation.take(.words("Tere."), options: english) == .typed(appName: "Notes", asSpoken: .tooSlow))
        // The next has waited its time out already: it goes in at once.
        #expect(await slow.dictation.take(.words("Nägemist."), heardAt: .now - .seconds(5), options: english)
                == .typed(appName: "Notes", asSpoken: .tooSlow))
        #expect(slow.field.text == "Tere. Nägemist.")
        #expect(slow.model.requests.count <= 1)
        #expect(Dictation.Limits().typeIn == .seconds(3))
    }

    @Test func whatIsSaidIntoAPasswordFieldGoesToNoModel() async {
        let (dictation, field, model) = await make { _ in "secret" }
        field.change { $0.secure = true }
        #expect(await dictation.take(.words("salajane"), options: english) == .secure)
        #expect(await dictation.take(.takeBack, options: english) == .nothingToChange)
        #expect(field.text == "")
        #expect(model.requests.isEmpty)
    }

    @Test func aFieldThatTurnedIntoAPasswordFieldIsLeftAlone() async {
        let (dictation, field, model) = await make { _ in "x" }
        _ = await dictation.take(.words("Hello."), options: asSpoken)
        field.change { $0.secure = true }
        #expect(await dictation.take(.takeBack, options: asSpoken) == .refused(.secure))
        #expect(await dictation.take(.rewrite(.shorter), options: asSpoken) == .refused(.secure))
        #expect(field.text == "Hello.")
        #expect(model.requests.isEmpty)
    }
}

/// Text goes only where it was said, however long it takes to get there.
@Suite struct DictationWhereTests {
    private let english = Dictation.Options(typeIn: "en")
    private let asSpoken = Dictation.Options()

    /// The user says "Tere." and does `next` while the model translates it.
    private func translating(into field: FakeTextField = FakeTextField(), _ next: @escaping @Sendable (FakeTextField) -> Void)
        async -> (result: DictationResult, field: FakeTextField) {
        let model = FakeRewriter { _ in next(field); return "Hello." }
        let dictation = Dictation(field: field, limits: .init(typeIn: .seconds(30))) { model }
        await dictation.begin()
        return (await dictation.take(.words("Tere."), options: english, said: field.here), field)
    }

    @Test func aTranslationIsNotTypedWhereTheUserWentMeanwhile() async {
        let moves: [(String, @Sendable (inout FakeTextField.State) -> Void)] = [
            ("another app", { $0.pid = 8; $0.field = 2; $0.text = "Theirs"; $0.caret = 6 }),
            ("another field", { $0.field = 2; $0.text = "Theirs"; $0.caret = 6 }),
            ("another place in the same text", { $0.caret = 2 }),
            ("a selection", { $0.caret = 0; $0.selected = 4 }),
            ("a selection from the caret on", { $0.selected = 2 }),
        ]
        for (where_, move) in moves {
            let field = FakeTextField()
            field.change { $0.text = "Mine and more"; $0.caret = 5 }
            let (result, _) = await translating(into: field) { $0.change(move) }
            #expect(result == .elsewhere(text: "Hello."), "\(where_)")
            #expect(field.typed.isEmpty, "\(where_)")
        }
        // Still there: it goes in, over what was selected as it was said.
        let field = FakeTextField()
        field.change { $0.text = "Mine old"; $0.caret = 5; $0.selected = 3 }
        #expect(await translating(into: field) { _ in }.result == .typed(appName: "Notes", asSpoken: nil))
        #expect(field.text == "Mine Hello.")
    }

    @Test func theSameHoldsForWordsThatNeedNoModel() async {
        let (field, model) = (FakeTextField(), FakeRewriter { _ in "" })
        let dictation = Dictation(field: field) { model }
        await dictation.begin()
        let said = field.here
        field.change { $0.pid = 8 }
        #expect(await dictation.take(.words("Hello."), options: asSpoken, said: said) == .elsewhere(text: "Hello."))
        let line = await dictation.take(.lineBreak(paragraph: false), options: asSpoken, said: said)
        #expect(line == .elsewhere(text: ""))
        #expect(line.notice?.contains("no new line") == true)
        #expect(field.text.isEmpty)
        // A moment later, the caret is only the user's next keys; an app that says little is taken as it comes.
        field.change { $0.pid = 7 }
        field.userTypes("ok")
        #expect(await dictation.take(.words("Hello."), options: asSpoken, said: said) == .typed(appName: "Notes", asSpoken: nil))
        #expect(await dictation.take(.words("Bye."), options: asSpoken, said: DictationSpot(pid: 7)) == .typed(appName: "Notes", asSpoken: nil))
    }

    /// Said while the one before it was still being translated or changed: that one has moved the caret since.
    @Test func whatIsTypedHereMeanwhileIsNoMoveOfTheUsers() async {
        let field = FakeTextField()
        let model = FakeRewriter { request in request.text.count > 20 ? "Short." : "Translated." }
        let dictation = Dictation(field: field, limits: .init(typeIn: .seconds(30), edit: .seconds(30))) { model }
        await dictation.begin()
        let said = field.here
        _ = await dictation.take(.words("Üks."), options: english, said: said)
        #expect(await dictation.take(.words("Kaks."), options: english, said: said) == .typed(appName: "Notes", asSpoken: nil))
        #expect(field.text == "Translated. Translated.")
        let before = field.here
        #expect(await dictation.take(.rewrite(.shorter), options: asSpoken, said: before) == .rewrote(undoable: true))
        // It waited behind the change for ten seconds.
        #expect(await dictation.take(.words("And more."), heardAt: .now - .seconds(10), options: asSpoken, said: before)
                == .typed(appName: "Notes", asSpoken: nil))
        #expect(field.text == "Short. And more.")
        // The user clicked back to the start in that time: not there.
        field.change { $0.caret = 0 }
        #expect(await dictation.take(.words("Last."), heardAt: .now - .seconds(10), options: asSpoken, said: before)
                == .elsewhere(text: "Last."))
    }

    /// A terminal says where its cursor is in all it has printed: a line more, and it is elsewhere, but the user isn't.
    @Test func inATerminalOnlyTheAppAndTheFieldSayWhereTheUserIs() async {
        let prints: [@Sendable (inout FakeTextField.State) -> Void] = [
            { $0.text = "a line more\n> "; $0.caret = 14 }, { $0.text = ""; $0.caret = 0 },
            { $0.text = "more"; $0.caret = 0; $0.selected = 4 },
        ]
        for print in prints {
            let field = FakeTextField()
            field.change { $0.terminal = true; $0.text = "> "; $0.caret = 2 }
            #expect(await translating(into: field) { $0.change(print) }.result == .typed(appName: "Notes", asSpoken: nil))
            // One that needs no model, but had to wait.
            let dictation = Dictation(field: field) { nil }
            let said = field.here
            field.change(print)
            let result = await dictation.take(.words("ls"), heardAt: .now - .seconds(10), options: asSpoken, said: said)
            #expect(result == .typed(appName: "Notes", asSpoken: nil))
        }
        for move in [{ $0.pid = 8 }, { $0.field = 2 }] as [@Sendable (inout FakeTextField.State) -> Void] {
            let field = FakeTextField()
            field.change { $0.terminal = true }
            #expect(await translating(into: field) { $0.change(move) }.result == .elsewhere(text: "Hello."))
        }
    }

    /// The user went to another text and dictates on there: no space before the first word.
    @Test func theFirstWordsInAnotherFieldFollowNothing() async {
        let field = FakeTextField()
        let dictation = Dictation(field: field) { nil }
        await dictation.begin()
        for words in ["One.", "Two."] { _ = await dictation.take(.words(words), options: asSpoken, said: field.here) }
        field.change { $0.pid = 8; $0.field = 2; $0.text = ""; $0.caret = 0 }
        for words in ["Three.", "Four."] { _ = await dictation.take(.words(words), options: asSpoken, said: field.here) }
        #expect(field.typed == ["One.", " Two.", "Three.", " Four."])
    }

    @Test func aPasswordSaidGoesNowhereElse() async {
        let (field, model) = (FakeTextField(), FakeRewriter { _ in "secret" })
        let dictation = Dictation(field: field) { model }
        await dictation.begin()
        field.change { $0.secure = true }
        let said = field.here
        field.change { $0.secure = false; $0.field = 2 }
        for options in [english, asSpoken] {
            #expect(await dictation.take(.words("salajane"), options: options, said: said) == .secure)
        }
        #expect(field.text.isEmpty && model.requests.isEmpty)
    }

    @Test func aSentenceBelongsWhereItsVoiceEnded() {
        let start = ContinuousClock.now
        func at(_ seconds: Double) -> ContinuousClock.Instant { start + .seconds(seconds) }
        let notes = DictationSpot(pid: 1, field: 1), slack = DictationSpot(pid: 2, field: 1)
        var places = DictationWhereabouts()
        places.saw(notes, askedAt: at(0), seenAt: at(0.01))
        places.saw(notes, askedAt: at(1), seenAt: at(1.01))
        // The voice ended at 1.5; the last partial came once the user had switched to Slack.
        places.saw(slack, askedAt: at(1.8), seenAt: at(1.81))
        let first = places.sentence(heardAt: at(2), voiceEnded: at(1.5))
        #expect(places.spot(of: first) == notes)
        // The next one, said in Slack, too short for a look before its end.
        places.saw(slack, askedAt: at(5), seenAt: at(5.01))
        let second = places.sentence(heardAt: at(5.5), voiceEnded: at(4.9))
        // Looks after it say nothing about it.
        places.saw(notes, askedAt: at(6), seenAt: at(6.01))
        #expect(places.spot(of: second) == slack)
        #expect(places.spot(of: first) == notes)
        // Without a voice to go by, the last look; without one of its own, where the user was before.
        var plain = DictationWhereabouts()
        plain.saw(notes, askedAt: at(0), seenAt: at(0))
        let one = plain.sentence(heardAt: at(1), voiceEnded: nil), two = plain.sentence(heardAt: at(2), voiceEnded: nil)
        #expect(plain.spot(of: one) == notes && plain.spot(of: two) == notes)
        var none = DictationWhereabouts()
        let unknown = none.sentence(heardAt: at(1), voiceEnded: nil)
        #expect(none.spot(of: unknown) == nil)
    }
}

@Suite struct DictationLedgerTests {
    private func piece(_ text: String, at location: Int?, field: UInt = 1) -> DictatedPiece {
        DictatedPiece(text: text, place: location.map { DictationPlace(pid: 1, field: field, location: $0) })
    }

    @Test func itIsWhatStandsTogether() {
        var ledger = DictationLedger()
        ledger.begin()
        #expect(ledger.it == nil)
        ledger.typed(piece("One.", at: 0))
        ledger.typed(piece(" Two.", at: 4))
        ledger.typed(piece("Elsewhere.", at: 50))
        ledger.typed(piece(" 👋🏽 Too.", at: 60))
        #expect(ledger.it?.piece == piece("Elsewhere. 👋🏽 Too.", at: 50))
        ledger.typed(piece(" In another field.", at: 70, field: 2))
        #expect(ledger.it?.count == 1)
        ledger.typed(piece("Unknown.", at: nil))
        #expect(ledger.it?.piece == piece("Unknown.", at: nil))
    }

    @Test func aPieceStandsOnlyWhereItWasTypedAndAsItWas() {
        let tere = piece("Tere 👋🏽", at: 3)
        let caret = tere.end!
        #expect(caret.location == 3 + "Tere 👋🏽".utf16.count)
        #expect(tere.stands(in: "Oh Tere 👋🏽 ja", caret: caret))
        #expect(!tere.stands(in: "Oh tere 👋🏽 ja", caret: caret))
        #expect(!tere.stands(in: "Oh Tere", caret: caret), "shorter than it was")
        #expect(!piece("Tere", at: nil).stands(in: "Tere", caret: caret))
        // Editors swap kinds of space and line break.
        #expect(piece(" a\nb", at: 0).stands(in: "\u{A0}a\u{2028}b", caret: DictationPlace(pid: 1, field: 1, location: 4)))
    }
}
