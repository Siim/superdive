import Foundation
import Testing
@testable import SuperdiveCore

/// The app an Estonian request names, for background mode (`Grammar.namedApp`): the same request in English is placed the
/// same way. Estonian says "in" with the word's ending ("Notesis", "Notesisse"), and puts it anywhere in the sentence.
@Suite struct EstonianAppNameTests {
    private static let apps = ["Calculator", "Calendar", "Notes", "Safari", "Google Chrome", "Mail", "Preview", "Messages", "Photos",
                               "Music", "Maps", "Reminders", "Contacts", "TextEdit", "T3 Code (Nightly)", "System Settings", "Microsoft Word"]

    private func named(_ request: String) -> String? { Grammar.namedApp(in: request, apps: Self.apps) }

    @Test(arguments: [
        // "open Calculator and compute …"
        ("Ava Kalkulaator ja arvuta 12 korda 7", "Calculator"), ("ava kalkulaator ning arvuta 12 korda 7", "Calculator"),
        ("ava Calculator, arvuta 12 korda 7", "Calculator"), ("Ava rakendus Kalkulaator ja arvuta 12 korda 7", "Calculator"),
        ("ava palun Notes ja kirjuta poenimekiri", "Notes"), ("käivita TextEdit ja kirjuta tere", "TextEdit"),
        ("ava märkmed ja kirjuta poenimekiri", "Notes"), ("ava kalender ja vaata homset päeva", "Calendar"),
        ("ava meeldetuletused ja lisa piim", "Reminders"), ("ava kontaktid ja otsi Anna", "Contacts"),
        ("ava fotod ja leia Tartu pildid", "Photos"), ("ava sõnumid ja otsi Anna", "Messages"),
        ("ava muusika ja loo uus esitusloend", "Music"), ("ava kaardid ja otsi Tartu", "Maps"),
        ("ava Word ja kirjuta kiri", "Microsoft Word"), ("ava T3 Code ja vaata buildi", "T3 Code (Nightly)"),
        // "go to Notes and …", "use Calculator to …"
        ("mine Notesisse ja kirjuta tere", "Notes"), ("lülitu rakendusele Notes ja kirjuta tere", "Notes"),
        ("mine rakendusse Safari ja ava uus vaheleht", "Safari"), ("lülitu Safarisse ja ava uus vaheleht", "Safari"),
        ("kasuta kalkulaatorit ja arvuta 12 korda 7", "Calculator"), ("kasuta Kalkulaatorit, et arvutada 12 korda 7", "Calculator"),
        // "in Calculator …", "… in Calculator"
        ("Kalkulaatoris arvuta 12 korda 7", "Calculator"), ("arvuta 12 korda 7 Kalkulaatoris", "Calculator"),
        ("arvuta Kalkulaatoris 12 korda 7", "Calculator"), ("arvuta kalkulaatoriga 12 korda 7", "Calculator"),
        ("Hei Superdive, arvuta Calculatoris 12 korda 7, palun", "Calculator"), ("kirjuta Notesisse poenimekiri", "Notes"),
        ("lisa Notesis uus märge", "Notes"), ("ava Safaris uus vaheleht", "Safari"), ("otsi Mail'is Anna kirja", "Mail"),
        ("vaata T3 Code'is, kas build läks läbi", "T3 Code (Nightly)"), ("pööra pilti rakenduses Preview", "Preview"),
        ("pööra pilti Preview rakenduses", "Preview"), ("kirjuta Notesi äpis tere", "Notes"),
        ("think hard: arvuta Kalkulaatoris 12 korda 7", "Calculator"),
        // One app, and words that only look like another's: the topic, not a place.
        ("kirjuta Notesisse meeldetuletus piima kohta", "Notes"), ("lisa Notesisse Maili aadress", "Notes"), ("otsi Mail'is kiri koosoleku kohta", "Mail"),
        ("kirjuta Notesisse kolm lauset muusikast", "Notes"), ("lisa Notesisse uus rida ja salvesta", "Notes"), ("kirjuta Wordis kiri klientidele", "Microsoft Word"),
        ("ava Notes ja kirjuta sinna fotode nimekiri", "Notes"), ("otsi Safaris kaardid ja hinnad", "Safari"),
        // Another app as what it is about, or as who sent it.
        ("kirjuta Notesisse Safari kohta", "Notes"), ("lisa Notesisse Safari nippide nimekiri", "Notes"), ("vasta Mailis Safari kirjale", "Mail"),
        ("in Mail find the email from Safari", "Mail"), ("in Mail reply to the message from Notes", "Mail"),
    ])
    func theAppAnEstonianRequestNamesIsFound(request: String, app: String) {
        #expect(named(request) == app)
    }

    /// These stay in front: an app only opened, what the user looks at, a lesson, no app or two, and English.
    @Test(arguments: [
        // Only opened, or brought to the front.
        "ava Kalkulaator", "ava kalender", "käivita Notes", "mine Safarisse", "lülitu Safarisse", "lülitu rakendusele Notes",
        "mine rakendusse Safari", "too ette Kalkulaator", "too Safari ette", "ava uuesti Notes",
        // What is on the screen now.
        "vasta sellele kirjale Mailis", "ava see Safaris", "kopeeri see Notesisse", "ava Kalkulaator ja arvuta need kokku",
        "pane seda Notesisse", "salvesta selle lehe link Notesisse", "kirjuta siia, mis Notesis on",
        // A lesson or a question about where something is.
        "kuidas ma Kalkulaatoris protsenti arvutan", "kus on Safaris ajalugu", "näita mulle, kuidas Notesis tabelit teha",
        "õpeta mulle Kalkulaatorit",
        // No app, or a word that only sounds like one.
        "arvuta 12 korda 7", "kirjuta kiri Annale", "leia mu pildid ja saada Annale", "mis mul homme kalendris on",
        "lisa kalendrisse hambaarst reedel kell 10", "otsi muusikast midagi rahulikku", "loe mulle viimased sõnumid ette",
        "tee kaardile märge", "mängi muusikat", "kas meil on homme koosolek", "vaata kalendrist, millal ma vaba olen",
        "kirjuta: ava Kalkulaator ja arvuta", "kirjuta \"Notesis on tere\"",
        // Two apps: which one is worked in isn't said.
        "kopeeri Safaris aadress ja kleebi Notesisse", "kopeeri Safarist lehe aadress Notesisse", "kopeeri Mailist Anna aadress Notesisse", "võta Safarist aadress ja pane Notesisse",
        "võta Mailist aadress ja pane Notesisse", "kopeeri aadress Safarist Notesisse", "kopeeri Safari lehelt tekst ja kleebi see Notesisse",
        "tõsta tekst Notesilt TextEditile", "vii pilt Photosist Previewsse", "saada tabel Wordist Maili", "kopeeri Google Chrome'ist link Notesisse", "too Notesist tekst Wordi",
        "kopeeri märkmetest nimekiri Maili", "kopeeri kalendrist sündmus märkmetesse", "tõsta fotodest pilt Notesisse", "lisa kontaktidest Anna number kalendrisse",
        "võta Safari aadress ja pane Notesisse", "kopeeri Safari link Notesisse", "in Notes write down the address from Safari", "copy the email from Mail to Notes",
        "copy the page address from Safari to Notes", "copy the address from Safari and paste it in Notes", "take the total from Calculator and put it in Notes", "in Notes paste the link from Safari",
        "move the text from Notes to TextEdit", "in Calculator copy the total from calculator to notes",
        // English that only looks like an ending.
        "find cheap safaris in Kenya", "book two safaris", "read my mails", "compare the previews", "what are photos",
        "make the notes bigger", "find safaris",
    ])
    func whatIsNotForAnAppBehindStaysInFront(request: String) {
        #expect(named(request) == nil)
    }

    @Test func openingAnAppByItsEstonianNameNeedsNoModel() {
        for (request, app) in [("ava kalkulaator", "Calculator"), ("ava märkmed", "Notes"), ("käivita kalender", "Calendar")] {
            #expect(Grammar.parse(request, apps: Self.apps) == .openApp(app), "\(request)")
        }
        // Only where the app is installed.
        #expect(Grammar.parse("ava kalkulaator", apps: ["Notes"]) == nil)
    }

    @Test func whatPointsAtTheScreenIsKnownInEstonianToo() {
        for request in ["vasta sellele kirjale", "tõlgi see ära", "mida see tähendab", "kustuta need read", "pane siia pealkiri",
                        "loe seda", "mis selles tabelis on"] {
            #expect(Grammar.refersToUserScreen(request), "\(request)")
        }
        for request in ["arvuta 12 korda 7", "see my notes in Calculator", "I need to compute 12 times 7", "kirjuta \"see on tore\" Notesisse",
                        "ava seest", "seenekaart Mapsis", "find a seesaw"] {
            #expect(!Grammar.refersToUserScreen(request), "\(request)")
        }
    }
}
