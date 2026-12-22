import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct HiddenAppsCommandTests {
    static let apps = ["Notes", "Signal", "Safari", "Mail", "1Password", "Google Chrome", "WhatsApp"]

    @Test(arguments: [
        ("Hide Signal from Superdive", "signal"),
        ("hide Signal from Superdive.", "signal"),
        ("Hey Superdive, please hide the Signal app from yourself", "the signal app"),
        ("Superdive, hide 1Password from you", "1password"),
        ("Can you hide Google Chrome from Superdive?", "google chrome"),
        ("always hide WhatsApp from Superdive", "whatsapp"),
        ("Keep Signal hidden from Superdive", "signal"),
        ("Never show Signal to Superdive", "signal"),
        ("don't show Signal to Superdive", "signal"),
        ("Don\u{2019}t let Superdive see Signal", "signal"),
        ("hide Signal from super dive", "signal"),
        ("hide Signal and WhatsApp from Superdive", "signal and whatsapp"),
        ("Peida Signal Superdive'i eest", "signal"),
        ("peida Signal ära Superdive'i eest", "signal"),
        ("Palun peida Superdive'i eest Signal", "signal"),
        ("peida Signal Superdivei eest ära", "signal"),
        ("peida Signal enda eest", "signal"),
        ("Varja Signalit Superdive'i eest", "signalit"),
        ("Ära näita Signalit Superdive'ile", "signalit"),
        ("ära enam kunagi näita Superdive'ile Signalit", "signalit"),
        ("Ära lase Superdive'il Signalit näha", "signalit"),
    ])
    func hides(_ sentence: String, _ name: String) {
        guard case .hide(let found, _) = HiddenAppsCommand.parse(sentence) else {
            Issue.record("not taken as hiding: \(sentence) -> \(String(describing: HiddenAppsCommand.parse(sentence)))")
            return
        }
        #expect(found == name)
    }

    @Test(arguments: [
        ("Stop hiding Signal", "signal", false),
        ("stop hiding Signal from Superdive", "signal", true),
        ("unhide Signal", "signal", false),
        ("Don't hide Signal from Superdive anymore", "signal", true),
        ("don't hide Signal any more", "signal", false),
        ("Show Signal to Superdive again", "signal", true),
        ("Let Superdive see Signal", "signal", true),
        ("Lõpeta Signali peitmine", "signali", false),
        ("lõpeta Signali peitmine Superdive'i eest", "signali", true),
        ("Ära enam peida Signalit", "signalit", false),
        ("ära peida Signalit enam", "signalit", false),
        ("Ära peida Signalit Superdive'i eest", "signalit", true),
        ("Näita Signalit jälle Superdive'ile", "signalit", true),
        ("näita Superdive'ile Signalit", "signalit", true),
        ("Lase Superdive'il jälle Signalit näha", "signalit", true),
    ])
    func shows(_ sentence: String, _ name: String, _ saysSuperdive: Bool) {
        #expect(HiddenAppsCommand.parse(sentence) == .show(name, saysSuperdive: saysSuperdive), "\(sentence)")
    }

    @Test(arguments: [
        "Hide this app from Superdive", "hide this from Superdive", "don't let Superdive see this app",
        "peida see rakendus Superdive'i eest", "ära näita seda Superdive'ile",
    ])
    func thisAppIsTheOneInFront(_ sentence: String) {
        #expect(HiddenAppsCommand.parse(sentence) == .hide(nil, saysSuperdive: true), "\(sentence)")
    }

    @Test(arguments: [
        "Which apps are hidden from Superdive?", "what's hidden from Superdive", "Millised rakendused on Superdive'i eest peidetud?",
        "mis äpid on Superdive'i eest peidetud",
    ])
    func lists(_ sentence: String) {
        #expect(HiddenAppsCommand.parse(sentence) == .list, "\(sentence)")
    }

    /// Sentences with the same words that mean something else: they go on to the Grammar and the Brain as before.
    static let others = [
        "hide Signal", "hide Safari", "hide the window", "hide this", "hide others", "hide everything", "hide it from you",
        "hide the sidebar", "hide the toolbar in Safari", "hide my desktop icons", "hide the Dock", "press command H",
        "hide this row in Numbers", "hide the answer from the students", "hide my status from Anna in Slack",
        "show Signal", "show me Signal", "show hidden files", "show the hidden files in Finder", "show my calendar",
        "open Signal", "open Hidden Bar", "search for hidden cameras", "type hide Signal from the list",
        "write Anna that I hid the present from her", "find the hide button", "click Hide",
        "let me see Signal", "don't show notifications", "stop showing me notifications", "stop sharing my screen",
        "stop", "stop talking", "turn off voice replies", "what is Superdive", "open Superdive settings", "tell me about superdive",
        "show me how to hide a column", "how do I hide an app from the Dock", "remember that I use Signal for family",
        "when I snap, hide the window", "tell Superdive thread to fix the tests", "in T3 Code open the hide feature thread",
        "peida aken", "peida Signal", "peida külgriba", "näita mulle Signalit", "näita peidetud faile", "ava Signal",
        "ära peida seda", "peida see veerg", "otsi peidetud kaameraid", "kirjuta Annale et ma peitsin kingituse ära",
        "lõpeta", "lõpeta jagamine", "näita kalendrit", "varjata akent", "mis on Superdive",
    ]

    @Test(arguments: others)
    func leavesOtherSentencesAlone(_ sentence: String) {
        #expect(HiddenAppsCommand.parse(sentence) == nil, "\(sentence)")
    }

    /// None of this command's sentences was another command's before.
    @Test(arguments: [
        "Hide Signal from Superdive", "hide Signal and WhatsApp from Superdive", "Never show Signal to Superdive",
        "don't let Superdive see Signal", "Hide this app from Superdive", "stop hiding Signal", "unhide Signal",
        "Show Signal to Superdive again", "Let Superdive see Signal", "Which apps are hidden from Superdive?",
        "Peida Signal Superdive'i eest", "Ära näita Signalit Superdive'ile", "Lõpeta Signali peitmine",
        "Ära enam peida Signalit", "Millised rakendused on Superdive'i eest peidetud?",
    ])
    func noOtherCommandWantsTheseSentences(_ sentence: String) {
        #expect(HiddenAppsCommand.parse(sentence) != nil)
        #expect(Grammar.parse(sentence, apps: Self.apps) == nil)
        #expect(!Grammar.isFastCommand(sentence))
        #expect(!Grammar.isRestyle(sentence))
        #expect(Grammar.parseStandingRule(sentence) == nil)
        #expect(Grammar.memoryCommand(sentence) == nil)
        #expect(VoiceReplyCommand.parse(sentence) == nil)
        #expect(T3CodeVoiceCommand.parse(sentence) == nil)
        #expect(SpokenControl.parse(sentence) == nil)
    }

    @Test func aNameIsTriedAsSaidAndWithoutItsEnding() {
        #expect(HiddenAppsCommand.spellings(of: "the signal app") == ["signal"])
        #expect(HiddenAppsCommand.spellings(of: "signalit").contains("signal"))
        #expect(HiddenAppsCommand.spellings(of: "signali").contains("signal"))
        #expect(HiddenAppsCommand.spellings(of: "signal'it").contains("signal"))
        #expect(HiddenAppsCommand.spellings(of: "signali rakendust").contains("signal"))
        #expect(HiddenAppsCommand.spellings(of: "mail").first == "mail")
        #expect(HiddenAppsCommand.several("signal and whatsapp") == ["signal", "whatsapp"])
        #expect(HiddenAppsCommand.several("signal ja whatsapp") == ["signal", "whatsapp"])
        #expect(HiddenAppsCommand.several("signal") == nil)
    }
}
