import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct VocabularyTests {
    private let words = Vocabulary("""
        Superscribe
        Haugas Development
        T3 Code
        hau gas = Haugas

        iPhone
        AI
        IT
        Together
        Node.js
        C++
        deploy
        """)

    @Test func readsOneEntryPerLine() {
        #expect(words.count == 11)
        #expect(words.words == ["Superscribe", "Haugas Development", "T3 Code", "Haugas", "iPhone", "AI", "IT", "Together",
                                "Node.js", "C++", "deploy"])
        #expect(Vocabulary("  \n = \n---\n").isEmpty)
        #expect(Vocabulary("= Haugas").words == ["Haugas"])
        #expect(Vocabulary("a = b = c").words == ["b = c"])
        #expect(Vocabulary((0..<500).map { "Name\($0)" }.joined(separator: "\n")).count == Vocabulary.maxEntries)
    }

    @Test(arguments: [
        ("open super scribe", "open Superscribe"),
        ("Super scribe is ready.", "Superscribe is ready."),
        ("SUPERSCRIBE, please", "Superscribe, please"),
        ("super-scribe and superscribe", "Superscribe and Superscribe"),
        ("super scribe's window, superscribe'i aken", "Superscribe's window, Superscribe'i aken"),
        ("write to haugas development today", "write to Haugas Development today"),
        ("ask hau gas about it", "ask Haugas about it"),
        ("Haugas said so", "Haugas said so"),
        ("a t3code thread in t 3 code", "a T3 Code thread in T3 Code"),
        ("my iphone and Iphone", "my iPhone and iPhone"),
        ("a i will help", "AI will help"),
        ("a node js server", "a Node.js server"),
        ("time to DEPLOY", "time to deploy"),
    ])
    func putsNamesRight(heard: String, written: String) {
        #expect(words.fix(heard) == written)
        #expect(words.fix(written) == written, "a second time changes nothing")
    }

    @Test(arguments: [
        "", "Nothing to see here.", "superscribed", "supers cribed", "Super. Scribe", "super, scribe", "a superscriber",
        "I want to get her a gift", "it is what it is", "Is it done?", "c is a letter", "Deploy it now.",
        "Tere, kuidas läheb?", "käes on 24. detsember", "hau, gas", "super\nscribe",
    ])
    func leavesOtherWordsAlone(sentence: String) {
        #expect(words.fix(sentence) == sentence)
    }

    @Test func whatTheUserSaysIsHeardIsTakenAtItsWord() {
        #expect(Vocabulary("it = IT").fix("ask it about it") == "ask IT about IT")
        #expect(Vocabulary("see plus plus = C++").fix("written in see plus plus") == "written in C++")
        #expect(Vocabulary("how gas = Haugas").fix("Howgas or how gas?") == "Haugas or Haugas?")
    }

    @Test func wordsAreAddedAndRemovedByLine() {
        var list = Vocabulary("Superscribe\nhau gas = Haugas\n")
        func add(_ word: String) -> Bool { list.add(word) }
        func remove(_ word: String) -> Bool { list.remove(word) }
        #expect(add("Tallinn"))
        #expect(list.text == "Superscribe\nhau gas = Haugas\nTallinn")
        #expect(!add("Tallinn"), "it is there already")
        #expect(!add("Haugas"))
        #expect(!add("  "))
        #expect(add("TALLINN"), "other capitals take the old one's line")
        #expect(list.text == "Superscribe\nhau gas = Haugas\nTALLINN")
        #expect(remove("haugas"))
        #expect(!remove("haugas"))
        #expect(list.text == "Superscribe\nTALLINN")
        #expect(list.fix("super scribe") == "Superscribe")
    }

    @Test func itIsKeptAsItsText() throws {
        let data = try JSONEncoder().encode(["words": words])
        #expect(try JSONDecoder().decode([String: Vocabulary].self, from: data)["words"] == words)
        #expect(try JSONDecoder().decode([String: String].self, from: data)["words"] == words.text)
    }

    @Test func theBrainHearsHowToSpellThemWithinItsRoom() throws {
        #expect(Vocabulary().spellingNote == nil)
        #expect(Vocabulary("Superscribe\nhau gas = Haugas").spellingNote
                == "Spell these names and terms exactly like this: Superscribe, Haugas.")
        let long = Vocabulary((0..<200).map { "Longish name \($0)" }.joined(separator: "\n"))
        let note = try #require(long.spellingNote)
        #expect(note.count < 600)
        // The longest instructions Settings takes and the longest note both reach the Brain whole.
        let instructions = String(repeating: "x", count: 1000) + "\n" + note
        #expect(BrainPrompt.instructionsSection(instructions)?.contains(note) == true)
    }

    /// The user's words come before app names, within Scribe's limits, and leave the apps half of them.
    @Test func keyTermsStayWithinScribesLimits() {
        let apps = (0..<140).map { "Application \($0)" }
        let many = (0..<200).map { "Term\($0)" }
        let terms = ScribeCodec.speechKeyterms(apps: apps, words: many)
        #expect(terms.first == "Superdive")
        #expect(terms[1] == "Term0")
        #expect(terms.count <= ScribeCodec.maxKeyterms)
        #expect(terms.reduce(0) { $0 + $1.count } <= ScribeCodec.maxKeytermCharactersTotal)
        #expect(terms.contains("Application 0"))
        #expect(terms.filter { $0.hasPrefix("Term") }.count == 50)
        #expect(ScribeCodec.speechKeyterms(apps: ["Mail"], words: []) == ScribeCodec.speechKeyterms(apps: ["Mail"]))
    }
}
