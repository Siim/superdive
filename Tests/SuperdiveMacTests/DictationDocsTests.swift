import Foundation
import SuperdiveCore
import Testing
@testable import SuperdiveMac

/// What the guides say about dictation, checked against the code.
@Suite struct DictationDocsTests {
    private func read(_ path: String) throws -> String {
        try String(contentsOf: DocsTests.root.appending(path: path), encoding: .utf8)
    }

    @Test func everyPhraseInTheGuideDoesWhatItSays() throws {
        let guide = try read("docs/user-guide.md")
        let phrases: [(String, DictationCommand)] = [
            ("scratch that", .takeBack), ("delete that", .takeBack), ("kustuta see", .takeBack),
            ("make it shorter", .rewrite(.shorter)), ("tee lühemaks", .rewrite(.shorter)),
            ("fix the grammar", .rewrite(.grammar)), ("paranda grammatika", .rewrite(.grammar)),
            ("make that a list", .rewrite(.list(numbered: false))), ("make that a numbered list", .rewrite(.list(numbered: true))),
            ("tee sellest nimekiri", .rewrite(.list(numbered: false))),
            ("translate that to Estonian", .rewrite(.translate("et"))), ("tõlgi see inglise keelde", .rewrite(.translate("en"))),
            ("new line", .lineBreak(paragraph: false)), ("new paragraph", .lineBreak(paragraph: true)),
            ("uus rida", .lineBreak(paragraph: false)), ("uus lõik", .lineBreak(paragraph: true)),
            ("type scratch that", .words("scratch that")),
            ("dictate in English", .setting(.typeIn("en"))), ("dikteeri inglise keeles", .setting(.typeIn("en"))),
            ("dictate as spoken", .setting(.typeIn(""))), ("dikteeri nagu räägin", .setting(.typeIn(""))),
            ("add Haugas to my words", .setting(.addWord("Haugas"))), ("lisa Haugas minu sõnadesse", .setting(.addWord("Haugas"))),
            ("remove Haugas from my words", .setting(.removeWord("Haugas"))),
            ("eemalda Haugas minu sõnadest", .setting(.removeWord("Haugas"))),
        ]
        for (phrase, command) in phrases {
            #expect(guide.contains("\"\(phrase)\""), "the guide doesn't say \(phrase)")
            #expect(DictationCommand.parse(phrase) == command, "\(phrase)")
        }
        for style in ["longer", "more formal", "less formal", "friendlier", "more polite", "simpler"] {
            #expect(DictationCommand.parse("make it \(style)") != nil, "\(style)")
        }
        for style in ["pikemaks", "ametlikumaks", "vabamaks", "sõbralikumaks", "viisakamaks", "lihtsamaks"] {
            #expect(DictationCommand.parse("tee \(style)") != nil, "\(style)")
        }
        #expect(DictationCommand.parse("scratch that idea") == nil)
        #expect(Vocabulary("Superscribe\nhau gas = Haugas").fix("super scribe and hau gas") == "Superscribe and Haugas")
        #expect(Vocabulary("It\nWill").fix("it will") == "it will")
    }

    @Test @MainActor func theGuidesGiveTheRealLimits() throws {
        let limits = Dictation.Limits()
        #expect(limits.typeIn == .seconds(3) && limits.edit == .seconds(12) && limits.memory == .seconds(120))
        #expect(DictationLanguage.all.count == 20)
        #expect(LiveSessionController.dictationWorkDuration > limits.edit, "the HUD says it until it is over")
        let guide = try read("docs/user-guide.md"), privacy = try read("docs/privacy.md")
        for claim in ["within 12 seconds", "3 seconds after you said the sentence", "until two minutes after you finish", "one of 20 languages"] {
            #expect(guide.contains(claim), "\(claim)")
        }
        #expect(privacy.contains("until two minutes after you finish or the screen locks"))
        #expect(DictationRewrite(change: .typeIn("en"), text: "x", before: String(repeating: "y", count: 900)).before.count == 300)
        #expect(privacy.contains("up to 300 characters you dictated just before it"))
        #expect(AppPreferences().dictationLanguage.isEmpty, "Same as spoken is the default")
    }
}
