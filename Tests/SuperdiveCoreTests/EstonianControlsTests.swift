import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// macOS has no Estonian, but websites and Estonian apps do. A control found by its name is judged by that name alone, so
/// "Kustuta" has to count as "Delete" does.
@Suite struct EstonianControlsTests {
    @Test(arguments: [
        "Saada", "Saada kiri", "Saada ära", "Salvesta ja saada", "Saatke", "Saadan", "Kustuta", "Kustuta jäädavalt", "KUSTUTA", "Kustutan konto",
        "Jah, kustuta", "Eemalda", "Eemalda ostukorvist", "Tühjenda prügikast", "Vii prügikasti", "Maksa", "Maksa 24,90 €", "Mine maksma", "Maksan", "Osta", "Osta kohe",
        "Telli", "Telli kohe", "Tellin ja maksan", "Edasi kassasse", "Vormista tellimus", "Vormista ost", "Kinnita", "Kinnita ja maksa", "Kinnitan", "Kinnita tellimus",
        "Allkirjasta", "Allkirjasta ID-kaardiga", "Mine allkirjastama", "Avalda", "Avalda kuulutus", "Postita", "Jaga", "Esita taotlus", "Esita avaldus", "Tasu arve",
        "Kanna üle", "Asenda", "Asenda kõik", "Kirjuta üle", "Hülga muudatused", "Desinstalli", "Vorminda", "Taaskäivita", "Logi välja", "Loobu tellimusest",
        // As some websites write it, with the dots apart from their letters.
        "Tu\u{308}hjenda",
    ])
    func whatAnEstonianButtonDoesIsAskedAbout(label: String) {
        #expect(RiskWords.isRisky(label))
        #expect(RiskWords.isRisky("the \"\(label)\" button"), "as the Brain describes it")
    }

    /// The same roots in words that do nothing: what is there, what was done, what things are called.
    @Test(arguments: [
        "Saadavus", "Saadaval", "Saadetud", "Saadetud kirjad", "Saadetis", "Saadetised", "Saaja", "Saatja", "Saated", "Saatkond", "Kuidas saada abi",
        "Soovin saada uudiskirja", "Tahan saada pakkumisi", "Kust saada ID-kaart", "Ostukorv", "Lisa ostukorvi", "Ostud", "Ostja", "Minu ostud", "Kostab", "Osta.ee", "www.osta.ee",
        "Tellimused", "Minu tellimused", "Tellimuse ajalugu", "Tellija", "Maksud", "Maksutagastus", "Makstud", "Makseviis", "Maksekorraldused", "Tasuta", "Tasuta tarne",
        "Kustutatud", "Hiljuti kustutatud", "Kustutuskumm", "Eemaldatud", "Kinnitatud", "Kinnitus", "Kinnitused", "Kinnitamata", "Allkirjastatud", "Allkirjad", "Avaldatud", "Avaldus",
        "Avaldused", "Postitus", "Postitused", "Postkast", "Jagatud minuga", "Jagatud", "Tühi", "Tühjendatud", "Asendaja", "Vorming", "Esita", "Esita video", "Esitatud taotlused",
        "Logi sisse", "Sisselogimine", "Salvesta", "Tühista", "Loobu", "Tagasi", "Edasi", "Otsi", "Ava", "Sulge", "Muuda", "Vasta", "Edasta", "Lisa", "Vali", "Laadi alla",
        "Ära kustuta", "Ärge saatke",
    ])
    func anOrdinaryEstonianWordIsNot(label: String) {
        #expect(!RiskWords.isRisky(label))
        #expect(!SafetyRules.isPaymentControl(label: label, target: nil))
        #expect(!SafetyRules.sendsContent(label: label, target: nil))
        #expect(!SafetyRules.deletesSelection(label: label, target: nil))
    }

    @Test(arguments: ["Maksa", "Maksa kohe", "Mine maksma", "Maksan", "Osta", "Ostke kohe", "Telli", "Tellin", "Edasi kassasse", "Vormista tellimus", "Vormista ost", "Tasu arve",
                      "Kinnita makse", "Kinnita tellimus", "Soorita makse", "Tee ülekanne", "Kanna üle", "Anneta", "Annetan 10 €", "Saada raha"])
    func anEstonianButtonThatPaysIsAPayment(label: String) {
        #expect(SafetyRules.isPaymentControl(label: label, target: nil))
        #expect(SafetyRules.isPaymentControl(label: nil, target: "the \"\(label)\" button"))
    }

    /// "Remove 24,90 €" takes it out of the cart.
    @Test func aPriceOnAButtonThatOnlyTakesItAwayIsNoPayment() {
        for label in ["Eemalda 24,90 €", "Kustuta 24,90 €", "Tühista 24,90 €", "Tagasi 24,90 €"] {
            #expect(!SafetyRules.isPaymentControl(label: label, target: nil), "\(label)")
        }
    }

    @Test func whatSendsAndWhatDeletesInEstonian() {
        for label in ["Saada", "Saada kiri", "Postita", "Avalda", "Jaga", "Esita taotlus", "Kanna üle"] {
            #expect(SafetyRules.sendsContent(label: label, target: nil), "\(label)")
            #expect(SafetyRules.sendsContent(label: nil, target: "the \(label) button"), "\(label)")
        }
        for label in ["Saada", "Postita", "Avalda", "Esita taotlus"] {
            #expect(RiskWords.sends(label) && Pilot.sends("the \"\(label)\" button"), "\(label)")
        }
        for label in ["Kustuta", "Maksa", "Kinnita", "Ära saada", "Loobu"] {
            #expect(!SafetyRules.sendsContent(label: label, target: nil) && !RiskWords.sends(label), "\(label)")
        }
        #expect(!Pilot.sends("the Loobu button under Saada"), "where it is doesn't count")
        for label in ["Kustuta", "Eemalda", "Vii prügikasti", "Kustutage"] {
            #expect(SafetyRules.deletesSelection(label: label, target: nil), "\(label)")
        }
    }

    /// A shop's last page: the button only says "Confirm" or "Continue".
    @Test func anEstonianCheckoutIsAPaymentPage() {
        func text(_ id: Int, _ label: String) -> UIElement { UIElement(id: id, role: "AXStaticText", label: label, frame: CGRect(x: 0, y: 20 * id, width: 90, height: 18)) }
        #expect(SafetyRules.isPaymentPage(window: "Maksmine – Pood"))
        #expect(SafetyRules.isPaymentPage(window: "Kassa | Pood"))
        #expect(SafetyRules.isPaymentPage(window: "Pood", elements: [text(1, "Kaardi number")]))
        #expect(SafetyRules.isPaymentPage(window: "Pood", elements: [text(1, "Makseviis")]))
        #expect(SafetyRules.isPaymentPage(window: "Pood", elements: [text(1, "Kokku"), text(2, "24,90 €")]))
        #expect(!SafetyRules.isPaymentPage(window: "Pood", elements: [text(1, "Vahesumma"), text(2, "24,90 €")]))
        #expect(!SafetyRules.isPaymentPage(window: "Maksud ja lõivud – Maksu- ja Tolliamet"))
        #expect(!SafetyRules.isPaymentPage(window: "Postimees: kokku tuli 200 inimest"))
        for label in ["Kinnita", "Jätka", "Edasi", "Nõustun"] {
            #expect(SafetyRules.mayConfirmPayment(step: Step(kind: .click, target: "the \(label) button"), label: label), "\(label)")
        }
        for label in ["Tagasi", "Eemalda", "Tühista"] {
            #expect(!SafetyRules.mayConfirmPayment(step: Step(kind: .click, target: "the \(label) button", risky: true), label: label), "\(label)")
        }
        #expect(SafetyRules.paymentTotal(target: nil, label: "Maksa", elements: [text(1, "Vahesumma 20,00 €"), text(2, "Kokku 24,90 €")]) == "24,90 €")
    }

    /// The whole way: the Brain didn't mark the step, and the vision engine sees no risk (what is found by name it isn't even
    /// asked about).
    @Test(arguments: [("Kustuta", ConfirmMode.countdown(.seconds(5))), ("Saada", .countdown(.seconds(5))), ("Maksa", .explicit), ("Saadetud", nil)] as [(String, ConfirmMode?)])
    func aButtonFoundByItsEstonianNameAsksTheGuard(label: String, mode: ConfirmMode?) async {
        let rig = PilotRig(reflexes: readyReflexes())
        rig.ax.find([UIElement(id: 7, role: "AXButton", label: label, frame: CGRect(x: 530, y: 480, width: 40, height: 40))])
        rig.guardian.answer.set(false)
        _ = await rig.run("click the \(label) button")
        #expect(rig.guardian.modes.get() == (mode.map { [$0] } ?? []))
        #expect(rig.hands.actions.get().isEmpty == (mode != nil))
    }
}
