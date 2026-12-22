import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct DictationCommandTests {
    @Test(arguments: [
        ("Scratch that.", DictationCommand.takeBack), ("scratch that", .takeBack), ("Delete that!", .takeBack),
        ("Undo that.", .takeBack), ("Please scratch that", .takeBack), ("Superdive, scratch that.", .takeBack),
        ("Kustuta see.", .takeBack), ("kustuta see ära palun", .takeBack), ("Võta tagasi.", .takeBack),
        ("Make it shorter.", .rewrite(.shorter)), ("make that a bit longer", .rewrite(.longer)),
        ("Make it more formal.", .rewrite(.moreFormal)), ("Make this friendlier, please.", .rewrite(.friendlier)),
        ("Tee lühemaks.", .rewrite(.shorter)), ("tee see natuke pikemaks", .rewrite(.longer)),
        ("Tee see ametlikumaks.", .rewrite(.moreFormal)), ("Tee sõbralikumaks!", .rewrite(.friendlier)),
        ("Fix the grammar.", .rewrite(.grammar)), ("Paranda grammatika.", .rewrite(.grammar)),
        ("Make that a list.", .rewrite(.list(numbered: false))), ("Turn it into a numbered list", .rewrite(.list(numbered: true))),
        ("Tee sellest nimekiri.", .rewrite(.list(numbered: false))),
        ("Translate that to Estonian.", .rewrite(.translate("et"))), ("translate it into German", .rewrite(.translate("de"))),
        ("Tõlgi see inglise keelde.", .rewrite(.translate("en"))), ("tõlgi soome keelde", .rewrite(.translate("fi"))),
        ("New line.", .lineBreak(paragraph: false)), ("Uus rida", .lineBreak(paragraph: false)),
        ("New paragraph", .lineBreak(paragraph: true)), ("Uus lõik.", .lineBreak(paragraph: true)),
        ("Dictate in English.", .setting(.typeIn("en"))), ("Dikteeri inglise keeles.", .setting(.typeIn("en"))),
        ("Dikteeri eesti keeles", .setting(.typeIn("et"))), ("Dictate as spoken.", .setting(.typeIn(""))),
        ("Dikteeri nagu räägin.", .setting(.typeIn(""))),
        ("Add Haugas to my words.", .setting(.addWord("Haugas"))),
        ("Add “T3 Code” to my vocabulary, please.", .setting(.addWord("T3 Code"))),
        ("Lisa Haugas minu sõnadesse.", .setting(.addWord("Haugas"))), ("Lisa minu sõnade hulka Õie Mägi", .setting(.addWord("Õie Mägi"))),
        ("Remove Haugas from my words.", .setting(.removeWord("Haugas"))),
        ("Kustuta Haugas minu sõnadest.", .setting(.removeWord("Haugas"))),
    ])
    func readsWhatIsSaid(sentence: String, command: DictationCommand) {
        #expect(DictationCommand.parse(sentence) == command, "\(sentence)")
    }

    /// These are dictated text, however much they sound like a command.
    @Test(arguments: [
        "Scratch that idea.", "I'd scratch that.", "Delete that file.", "Please delete that row from the table.",
        "Can you delete that?", "Delete that. Then call me.", "Undo that change.", "He said scratch that.",
        "Make it shorter than last time.", "Make it work.", "Make that Tuesday.", "Make it a priority.", "Could you make it shorter?",
        "Make it shorter?", "Make me a list.", "Make that a list of five.", "Fix the grammar in chapter two.", "Fix the build.",
        "Translate that to Klingon.", "Translate the page to Estonian.", "A new line of products.", "New line of shoes.",
        "New paragraph here.", "The new line", "Newlines are hard.", "Kustuta see fail.", "Kustuta see fail ära.",
        "Tee see valmis.", "Tee lühemaks kui eile.", "Tee kohvi.", "Tõlgi see leht inglise keelde.", "Uus rida riideid.",
        "Paranda auto ära.", "Dictate in English class.", "She can dictate in English.", "Dikteeri mulle kiri.", "Dictate a letter.",
        "Add milk to the list.", "Add this to my words.", "Lisa see minu sõnadesse.", "Add it to my calendar.", "Words fail me.",
        "Remove the item from my cart.", "Lisa tuleb homme.", "Type faster.", "Type the address.", "Kirjuta mulle.", "", "  ", "…",
        "Add a very long run of words that is no name at all to my words.",
    ])
    func typesEverythingElse(sentence: String) {
        #expect(DictationCommand.parse(sentence) == nil, "\(sentence)")
    }

    /// The way to dictate the very words: say "type" (or "kirjuta") first.
    @Test func typeInFrontTypesTheWords() {
        #expect(DictationCommand.parse("Type scratch that.") == .words("Scratch that."))
        #expect(DictationCommand.parse("type, make it shorter") == .words("make it shorter"))
        #expect(DictationCommand.parse("Kirjuta uus rida.") == .words("Uus rida."))
        #expect(DictationCommand.parse("Type type scratch that.") == .words("Type scratch that."))
        #expect(DictationCommand.parse("Type add Haugas to my words.") == .words("Add Haugas to my words."))
    }

    @Test func aModelGetsReadyOnTheFirstWordsOfAnEdit() {
        for partial in ["Make it", "make it sh", "Tee see", "tõlgi see ing", "Fix the gram"] {
            #expect(DictationCommand.mayRewrite(partial), "\(partial)")
        }
        for partial in ["", "Make", "Hello there", "Scratch that", "New line", "Dictate in", "I'll make it"] {
            #expect(!DictationCommand.mayRewrite(partial), "\(partial)")
        }
    }

    /// The commands said to Superdive itself don't take words from its other commands, nor they from these.
    @Test func settingsDontClashWithTheOtherCommands() {
        let settings = DictationPhrases.typeIn.keys.sorted()
            + ["add Haugas to my words", "lisa Haugas minu sõnadesse", "remove Haugas from my words", "kustuta Haugas minu sõnadest"]
        for phrase in settings {
            #expect(DictationSetting.parse(phrase) != nil, "\(phrase)")
            #expect(T3CodeVoiceCommand.parse(phrase) == nil, "\(phrase)")
            #expect(VoiceReplyCommand.parse(phrase) == nil, "\(phrase)")
            #expect(StandingRuleGrammar.parse(phrase) == nil, "\(phrase)")
            #expect(Grammar.memoryCommand(phrase) == nil, "\(phrase)")
            #expect(SpokenControl.parse(phrase) == nil, "\(phrase)")
            // "dictate …" types what follows; these few whole sentences are the settings instead.
            if let command = Grammar.parse(phrase, apps: ["Mail", "Notes"]) {
                #expect(phrase.hasPrefix("dictate ") && command == .type(String(phrase.dropFirst(8))), "\(phrase): \(command)")
            }
        }
        let others = [
            "stop", "wait", "undo", "copy that", "new tab", "delete", "scroll down", "open Notes", "type hello", "dictate hello world",
            "dictate: in English", "remember that my dog is Pontu", "forget my dog", "forget everything", "clear memory",
            "delete from memory my dog", "remove from memory my dog", "turn on voice replies", "stop talking",
            "when I snap, send the draft", "list sound rules", "remove the snap rule", "add a rule when I clap open Mail",
            "tell t3 code to run the tests", "what are my t3 threads", "clear the drawings", "make the text bigger", "kustuta joonised",
            "lisa arve kalendrisse", "add lunch tomorrow at noon to my calendar",
        ]
        for request in others { #expect(DictationSetting.parse(request) == nil, "\(request)") }
    }

    @Test func turningASentenceAwayTakesNoTime() {
        let sentence = "Make sure we send the report to everybody before Friday, please."
        let start = ContinuousClock.now
        for _ in 0..<2_000 {
            _ = DictationCommand.parse(sentence)
            _ = DictationSetting.parse(sentence)
        }
        #expect(start.duration(to: .now) < .seconds(1) + Starved.lag, "well under a millisecond each")
    }

    @Test func languagesHaveOneNameEach() {
        #expect(Set(DictationLanguage.all.map(\.code)).count == DictationLanguage.all.count)
        #expect(Set(DictationLanguage.all.map(\.estonian)).count == DictationLanguage.all.count)
        #expect(DictationLanguage(code: "et")?.name == "Estonian")
        #expect(DictationLanguage(code: "") == nil)
        #expect(DictationLanguage(code: "xx") == nil)
    }
}
