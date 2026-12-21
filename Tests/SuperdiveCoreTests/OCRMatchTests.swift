import CoreGraphics
import Foundation
import SuperdiveCore
import Testing

@Suite struct OCRMatchTests {
    private static func line(
        _ text: String,
        x: CGFloat = 100,
        y: CGFloat = 100,
        width: CGFloat = 90,
        height: CGFloat = 24,
        confidence: Float = 0.95
    ) -> ScreenTextLine {
        ScreenTextLine(
            text: text,
            frame: CGRect(x: x, y: y, width: width, height: height),
            confidence: confidence
        )
    }

    @Test func exactButtonMatchWinsOverPartialMatches() {
        let compose = Self.line("Compose", x: 40, y: 80)
        let composeNew = Self.line("Compose New Email", x: 240, y: 80, width: 160)
        let inbox = Self.line("Inbox", x: 40, y: 140)
        let lines = [composeNew, inbox, compose]

        #expect(OCRMatch.match(target: "Compose", in: lines) == .matched(compose))
        #expect(OCRMatch.match(target: "compose", in: lines) == .matched(compose))
        #expect(OCRMatch.match(target: "COMPOSE", in: lines) == .matched(compose))
    }

    @Test func stripsTrailingRoleWordsInEnglishAndEstonianAndSurroundingQuotes() {
        let compose = Self.line("Compose", x: 40, y: 80)
        let settings = Self.line("Settings", x: 40, y: 120)
        let kinnita = Self.line("Kinnita", x: 40, y: 160)
        let seaded = Self.line("Seaded", x: 40, y: 200)
        let abi = Self.line("Abi", x: 40, y: 240)
        let file = Self.line("File", x: 40, y: 280)
        let lines = [compose, settings, kinnita, seaded, abi, file]

        #expect(OCRMatch.match(target: "Compose button", in: lines) == .matched(compose))
        #expect(OCRMatch.match(target: "the \"Compose\" button", in: lines) == .matched(compose))
        #expect(OCRMatch.match(target: "'Settings' tab", in: lines) == .matched(settings))
        #expect(OCRMatch.match(target: "Kinnita nupp", in: lines) == .matched(kinnita))
        #expect(OCRMatch.match(target: "\"Kinnita\" nupp.", in: lines) == .matched(kinnita))
        #expect(OCRMatch.match(target: "Seaded vahekaart", in: lines) == .matched(seaded))
        #expect(OCRMatch.match(target: "Abi link", in: lines) == .matched(abi))
        #expect(OCRMatch.match(target: "File menu item", in: lines) == .matched(file))
    }

    @Test func exactUnstrippedMatchBeatsRoleStrippedMatchForLiteralLabels() {
        let newOnly = Self.line("New", x: 40, y: 40)
        let newTab = Self.line("New Tab", x: 180, y: 40)

        #expect(OCRMatch.match(target: "New Tab", in: [newOnly, newTab]) == .matched(newTab))
        #expect(OCRMatch.match(target: "the 'New Tab' button", in: [newOnly, newTab]) == .matched(newTab))
    }

    @Test func matchesEstonianDiacriticsInsensitively() {
        let sailita = Self.line("Säilita", x: 50, y: 50)
        let toolaud = Self.line("Töölaud", x: 50, y: 100)
        let ulevaade = Self.line("Ülevaade", x: 50, y: 150)
        let paringud = Self.line("Kõik päringud", x: 50, y: 200, width: 140)
        let sabloon = Self.line("Šabloonid", x: 50, y: 250)
        let lines = [sailita, toolaud, ulevaade, paringud, sabloon]

        #expect(OCRMatch.match(target: "Sailita", in: lines) == .matched(sailita))
        #expect(OCRMatch.match(target: "Säilita nupp", in: lines) == .matched(sailita))
        #expect(OCRMatch.match(target: "Toolaud vahekaart", in: lines) == .matched(toolaud))
        #expect(OCRMatch.match(target: "Ulevaade tab", in: lines) == .matched(ulevaade))
        #expect(OCRMatch.match(target: "Koik paringud", in: lines) == .matched(paringud))
        #expect(OCRMatch.match(target: "Sabloonid", in: lines) == .matched(sabloon))
    }

    @Test func scoresPhraseOverPrefixOverWordOverlapAndRespectsWordBoundaries() {
        let phrase = Self.line("Quick Export PDF", x: 40, y: 60, width: 140)
        let overlap = Self.line("Export as PDF", x: 40, y: 120, width: 120)
        let prefix = Self.line("Configuration", x: 40, y: 180, width: 120)
        let sidebar = Self.line("Sidebar", x: 40, y: 240, width: 90)

        // Phrase (820) beats word-overlap (650).
        #expect(OCRMatch.match(target: "Export PDF", in: [overlap, phrase]) == .matched(phrase))
        // Word-overlap matches when it is the only candidate.
        #expect(OCRMatch.match(target: "Export PDF", in: [overlap]) == .matched(overlap))
        // Prefix (740) matches short label.
        #expect(OCRMatch.match(target: "Config", in: [prefix]) == .matched(prefix))
        // Word boundary prevents clicking "Sidebar" when looking for "Bar".
        #expect(OCRMatch.match(target: "Bar", in: [sidebar]) == .none)
    }

    @Test func rejectsLongProseParagraphs() {
        let prose = Self.line(
            "Click the Compose button in the upper left corner of the window to start writing a new email draft today.",
            x: 120,
            y: 300,
            width: 640,
            height: 22
        )
        #expect(prose.text.count > 80)

        // Never clicks inside a long article/prose line.
        #expect(OCRMatch.match(target: "Compose", in: [prose]) == .none)
        #expect(OCRMatch.match(target: "Compose button", in: [prose]) == .none)

        // Still matches a real short button alongside the prose line.
        let button = Self.line("Compose", x: 40, y: 60)
        #expect(OCRMatch.match(target: "Compose button", in: [prose, button]) == .matched(button))
    }

    @Test func returnsAmbiguousForDuplicateDeleteButtons() {
        let topDelete = Self.line("Delete", x: 600, y: 120, width: 70, height: 24)
        let bottomDelete = Self.line("Delete", x: 600, y: 420, width: 70, height: 24)

        let outcome = OCRMatch.match(target: "Delete", in: [topDelete, bottomDelete])
        #expect(outcome == .ambiguous([topDelete, bottomDelete]))

        let buttonOutcome = OCRMatch.match(target: "Delete button", in: [topDelete, bottomDelete])
        #expect(buttonOutcome == .ambiguous([topDelete, bottomDelete]))
    }

    @Test func disambiguatesWithNearOnlyWhenOneIsWithin120AndOthersBeyond240() {
        // Centers: top = (635, 132), bottom = (635, 452) — 320 pt apart.
        let topDelete = Self.line("Delete", x: 600, y: 120, width: 70, height: 24)
        let bottomDelete = Self.line("Delete", x: 600, y: 440, width: 70, height: 24)
        let lines = [topDelete, bottomDelete]

        // Near top (dist ~18 pt <= 120) and far from bottom (dist ~302 pt > 240) -> unambiguous match.
        let nearTop = CGPoint(x: 640, y: 150)
        #expect(OCRMatch.match(target: "Delete", in: lines, near: nearTop) == .matched(topDelete))

        // Near bottom (dist ~12 pt <= 120) and far from top (dist ~308 pt > 240) -> unambiguous match.
        let nearBottom = CGPoint(x: 635, y: 440)
        #expect(OCRMatch.match(target: "Delete", in: lines, near: nearBottom) == .matched(bottomDelete))

        // Within 120 pt of top (~108 pt), but bottom is only 212 pt away (<= 240) -> still ambiguous!
        let tooCloseToOther = CGPoint(x: 635, y: 240)
        #expect(OCRMatch.match(target: "Delete", in: lines, near: tooCloseToOther) == .ambiguous([topDelete, bottomDelete]))

        // Midpoint: 160 pt from both (> 120 pt from either) -> ambiguous!
        let midpoint = CGPoint(x: 635, y: 292)
        #expect(OCRMatch.match(target: "Delete", in: lines, near: midpoint) == .ambiguous([topDelete, bottomDelete]))
    }

    @Test func filtersLowConfidenceLines() {
        let noisy = Self.line("Submit", x: 100, y: 100, confidence: 0.20)
        let crisp = Self.line("Submit", x: 400, y: 100, confidence: 0.92)

        #expect(OCRMatch.match(target: "Submit", in: [noisy]) == .none)
        #expect(OCRMatch.match(target: "Submit", in: [noisy], minConfidence: 0.15) == .matched(noisy))
        #expect(OCRMatch.match(target: "Submit", in: [noisy, crisp]) == .matched(crisp))
    }

    @Test func rejectsNegationContradictions() {
        let dontSave = Self.line("Don't Save", x: 200, y: 300, width: 100)
        let araSalvesta = Self.line("Ära salvesta", x: 200, y: 340, width: 110)

        #expect(OCRMatch.match(target: "Save button", in: [dontSave]) == .none)
        #expect(OCRMatch.match(target: "Don't Save button", in: [dontSave]) == .matched(dontSave))
        #expect(OCRMatch.match(target: "Salvesta nupp", in: [araSalvesta]) == .none)
        #expect(OCRMatch.match(target: "Ära salvesta", in: [araSalvesta]) == .matched(araSalvesta))
    }

    @Test func compactSummaryFormatsTopNonEmptyLinesWithNormalizedCoordinates() {
        let lines = [
            Self.line("   ", x: 0, y: 0, width: 10, height: 10),
            Self.line("Archive", x: 700, y: 360, width: 100, height: 40),
            Self.line("Compose", x: 0, y: 0, width: 100, height: 40),
            Self.line("Inbox", x: 350, y: 180, width: 100, height: 40),
        ]

        let summary = OCRMatch.compactSummary(of: lines, maxLines: 2)
        let rows = summary.split(separator: "\n").map(String.init)
        #expect(rows.count == 2)
        #expect(rows[0] == "[0.06,0.05] Compose")
        #expect(rows[1] == "[0.50,0.50] Inbox")

        let fullSummary = OCRMatch.compactSummary(
            of: lines,
            in: CGRect(x: 0, y: 0, width: 800, height: 400),
            maxLines: 10
        )
        let allRows = fullSummary.split(separator: "\n").map(String.init)
        #expect(allRows == [
            "[0.06,0.05] Compose",
            "[0.50,0.50] Inbox",
            "[0.94,0.95] Archive",
        ])

        #expect(OCRMatch.compactSummary(of: [], maxLines: 40).isEmpty)
        #expect(OCRMatch.compactSummary(of: lines, maxLines: 0).isEmpty)
    }

    @Test func stripsSpatialLandmarksViaHeadSliceAndIgnoresQuotedLandmarks() {
        let save = Self.line("Save", x: 120, y: 60)
        let archive = Self.line("Archive", x: 820, y: 640)
        let cancel = Self.line("Cancel", x: 220, y: 60)
        let lines = [save, archive, cancel]

        #expect(OCRMatch.match(target: "the Save button in the toolbar", in: lines) == .matched(save))
        #expect(OCRMatch.match(target: "the Archive button at the bottom right", in: lines) == .matched(archive))
        #expect(OCRMatch.match(target: "the Save button, top left", in: lines) == .matched(save))
        #expect(OCRMatch.match(target: "the Save button next to the \"Cancel\" button", in: lines) == .matched(save))
    }

    @Test func extractsInnerQuotedTextWhileIgnoringContractions() {
        let cont = Self.line("Continue", x: 400, y: 500)
        let submit = Self.line("Submit", x: 400, y: 560)
        let dontSave = Self.line("Don't Save", x: 200, y: 500)
        let lines = [cont, submit, dontSave]

        #expect(OCRMatch.match(target: "the green \"Continue\" button", in: lines) == .matched(cont))
        #expect(OCRMatch.match(target: "the green \"Continue\" button at the bottom right", in: lines) == .matched(cont))
        #expect(OCRMatch.match(target: "the blue 'Submit' button in the footer", in: lines) == .matched(submit))
        // Contraction apostrophes must not be mistaken for a quote pair.
        #expect(OCRMatch.match(target: "the \"Don't Save\" button", in: lines) == .matched(dontSave))
        #expect(OCRMatch.match(target: "Don't Save button", in: lines) == .matched(dontSave))
    }

    @Test func stripsExpandedEnglishAndEstonianTrailingRoleWords() {
        let remember = Self.line("Remember me", x: 100, y: 100, width: 120)
        let darkMode = Self.line("Dark Mode", x: 100, y: 140, width: 100)
        let email = Self.line("Email", x: 100, y: 180)
        let country = Self.line("Country", x: 100, y: 220)
        let volume = Self.line("Volume", x: 100, y: 260)
        let otsing = Self.line("Otsing", x: 100, y: 300)
        let tume = Self.line("Tume režiim", x: 100, y: 340, width: 120)
        let nõustu = Self.line("Nõustu", x: 100, y: 380)
        let seaded = Self.line("Seaded", x: 100, y: 420)
        let lines = [remember, darkMode, email, country, volume, otsing, tume, nõustu, seaded]

        #expect(OCRMatch.match(target: "the Remember me checkbox", in: lines) == .matched(remember))
        #expect(OCRMatch.match(target: "the Dark Mode toggle switch", in: lines) == .matched(darkMode))
        #expect(OCRMatch.match(target: "the Email input box", in: lines) == .matched(email))
        #expect(OCRMatch.match(target: "the Country dropdown", in: lines) == .matched(country))
        #expect(OCRMatch.match(target: "the Volume slider", in: lines) == .matched(volume))
        #expect(OCRMatch.match(target: "Otsing väli", in: lines) == .matched(otsing))
        #expect(OCRMatch.match(target: "Tume režiim lüliti", in: lines) == .matched(tume))
        #expect(OCRMatch.match(target: "Nõustu märkeruut", in: lines) == .matched(nõustu))
        #expect(OCRMatch.match(target: "Seaded menüü", in: lines) == .matched(seaded))
    }

    @Test func normalizesHyphenatedCompoundsBetweenTargetAndOCR() {
        let wifiHyphen = Self.line("Wi-Fi", x: 100, y: 100)
        let wifiJoined = Self.line("WiFi", x: 100, y: 100)
        let wifiNBH = Self.line("Wi\u{2011}Fi", x: 100, y: 100)
        let autoSave = Self.line("Auto-Save", x: 100, y: 160)

        #expect(OCRMatch.match(target: "WiFi", in: [wifiHyphen]) == .matched(wifiHyphen))
        #expect(OCRMatch.match(target: "the Wi-Fi toggle in the sidebar", in: [wifiJoined]) == .matched(wifiJoined))
        #expect(OCRMatch.match(target: "WiFi switch", in: [wifiNBH]) == .matched(wifiNBH))
        #expect(OCRMatch.match(target: "AutoSave checkbox", in: [autoSave]) == .matched(autoSave))
    }
}
