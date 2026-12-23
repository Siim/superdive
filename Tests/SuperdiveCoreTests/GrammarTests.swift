import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct GrammarTests {
    let apps = ["Safari", "Google Chrome", "Notes", "Mail", "Calculator", "System Settings", "Superscribe", "Superdive"]

    @Test(arguments: [
        ("Open Safari.", Command.openApp("Safari")),
        ("please launch chrome", .openApp("Google Chrome")),
        ("switch to the notes app", .openApp("Notes")),
        ("open system settings", .openApp("System Settings")),
        ("Click the Compose button.", .click(target: "the Compose button", kind: .click)),
        ("click on Send", .click(target: "the Send", kind: .click)),
        ("Where is the Export button?", .point("the Export button")),
        ("double click the photo", .click(target: "the photo", kind: .doubleClick)),
        ("right-click the file", .click(target: "the file", kind: .rightClick)),
        ("press return", .keys(KeyChord(key: "return"))),
        ("Hit the escape key", .keys(KeyChord(key: "escape"))),
        ("press command n", .keys(KeyChord(modifiers: [.command], key: "n"))),
        ("press command shift t", .keys(KeyChord(modifiers: [.command, .shift], key: "t"))),
        ("press page down", .keys(KeyChord(key: "pagedown"))),
        ("scroll down", .scroll(.down)),
        ("Scroll to the top of the page.", .scroll(.top)),
        ("where is the export button?", .point("the export button")),
        ("type: See you at five", .type("See you at five")),
        ("type \"Hello, World\"", .type("Hello, World")),
        ("write \"ok\"", .type("ok")),
        ("clear the drawings", .clearDrawings),
        ("Clear drawings.", .clearDrawings),
        ("please remove drawings", .clearDrawings),
        ("hide drawings", .clearDrawings),
        ("Hey Superdive, clear all the drawings please!", .clearDrawings),
        ("remove the drawings", .clearDrawings),
        ("hide the drawings", .clearDrawings),
    ])
    func parses(request: String, expected: Command) {
        #expect(Grammar.parse(request, apps: apps) == expected)
    }

    @Test func clearDrawingsCommandProducesClearDrawingsStep() {
        #expect(Command.clearDrawings.step == Step(kind: .clearDrawings))
    }

    @Test(arguments: [
        "email Anna that I'm running late",
        "open mail and write to Anna",
        "write an email to Anna",
        "open superstition",          // no such app
        "show me how to add a mask",  // teach: Brain
        "when is my flight",          // the calendar's own words are in CalendarPhraseTests
        "press the button then wait",
        "open super",                 // ambiguous: Superscribe / Superdive
    ])
    func leavesTheRestToTheBrain(request: String) {
        #expect(Grammar.parse(request, apps: apps) == nil)
    }

    /// Drawing is planned by the Brain with the app's own tools: no fast path reads "draw" or "drag", even with the app
    /// installed.
    @Test func drawRequestsAreNotFastPathed() {
        for request in ["draw a dog picture in Sketch", "Draw a rectangle", "drag the slider to the right",
                        "think hard: draw a simple cartoon dog in Sketch"] {
            #expect(Grammar.parse(request, apps: apps + ["Sketch"]) == nil, "\(request)")
        }
    }

    @Test func pressTheNamedControlClicksIt() {
        #expect(Grammar.parse("press the Continue button", apps: apps) == .click(target: "the Continue button", kind: .click))
    }

    /// Deictic targets ("it", "this", "that", "here", "under my cursor") and app-scoped "where is … in <App>"
    /// questions need the Brain's pointer, selection, and recent-task context rather than a blind fast path.
    @Test func deicticAndAppScopedRequestsGoToTheBrain() {
        let withITerm = apps + ["iTerm"]
        for request in [
            "click it", "click it for me", "click on it", "click this", "click that", "click that button",
            "double click this", "right-click that icon", "point at that", "show me this", "click here",
            "click the button under my cursor", "press on it", "open it", "open that",
            "where is Dark Mode in System Settings?",
        ] {
            #expect(Grammar.parse(request, apps: withITerm) == nil, "\(request)")
        }
        // Real control names that happen to start with "IT" still parse cleanly.
        #expect(Grammar.parse("click IT Support", apps: withITerm) == .click(target: "the IT Support", kind: .click))
    }

    @Test(arguments: [
        ("make the text yellow on black", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black))),
        ("change text to white on navy", TextStyleChange(textColor: .set(.white), backgroundColor: .set(.navy))),
        ("make text bigger", TextStyleChange(size: .bigger)),
        ("make the text bigger", TextStyleChange(size: .bigger)),
        ("make the text smaller", TextStyleChange(size: .smaller)),
        ("use large text", TextStyleChange(size: .preset(.large))),
        ("use extra large text", TextStyleChange(size: .preset(.extraLarge))),
        ("set text size to 20pt", TextStyleChange(size: .points(20))),
        ("reset text style", .reset),
        ("reset the text color", TextStyleChange(textColor: .reset)),
        ("reset background color", TextStyleChange(backgroundColor: .reset)),
        ("make the text yellow", TextStyleChange(textColor: .set(.yellow))),
        ("change the text colour to cyan", TextStyleChange(textColor: .set(.cyan))),
        ("change background to navy", TextStyleChange(backgroundColor: .set(.navy))),
        ("make the background black", TextStyleChange(backgroundColor: .set(.black))),
        ("change text to white and background to navy", TextStyleChange(textColor: .set(.white), backgroundColor: .set(.navy))),
        ("make the text #ffff00 on #000000", TextStyleChange(textColor: .set(StyleColor(hex: "#FFFF00")!), backgroundColor: .set(StyleColor(hex: "#000000")!))),
    ])
    func parsesRestyleCommands(request: String, expected: TextStyleChange) {
        #expect(Grammar.parse(request, apps: apps) == .restyle(expected))
        #expect(Grammar.isRestyle(request))
    }

    @Test func restyleGrammarRejectsInvalidAndAppSpecificRequestsAndFlagsLowContrast() {
        for invalid in [
            "make the text unicorn on black",
            "make the text in Notes bigger",
            "change the text in this email to blue",
            "make the text bold",
            "set text size to banana",
            "make the text yellow on black and open Safari",
            "make subtitles in Safari bigger",
            "make subtitles bold",
            "subtitles size banana",
            "22 subtitles",
            "tee tekst Notesis suuremaks",
            "tee tekst paksuks",
            "suurus banaan",
            "20 subtiitrid",
            "tee subtiitrid kollaseks ja ava Safari",
            "kuidas teksti suuremaks teha",
        ] {
            #expect(Grammar.parse(invalid, apps: apps) == nil, "\(invalid)")
            #expect(!Grammar.isRestyle(invalid), "\(invalid)")
        }

        // Non-restyle app/UI commands mentioning subtitles or colors must not mis-parse as `.restyle`.
        #expect(Grammar.parse("open Subtitles app", apps: []) == nil)
        #expect(Grammar.parse("open Subtitles app", apps: apps + ["Subtitles"]) == .openApp("Subtitles"))
        #expect(!Grammar.isRestyle("open Subtitles app"))

        #expect(Grammar.parse("click yellow button", apps: apps) == .click(target: "the yellow button", kind: .click))
        #expect(!Grammar.isRestyle("click yellow button"))

        #expect(Grammar.parse("click yellow subtitles", apps: apps) == .click(target: "the yellow subtitles", kind: .click))
        #expect(!Grammar.isRestyle("click yellow subtitles"))

        #expect(Grammar.parse("ava Subtiitrid", apps: apps + ["Subtiitrid"]) == .openApp("Subtiitrid"))
        #expect(!Grammar.isRestyle("ava Subtiitrid"))

        #expect(Grammar.parse("kliki kollast nuppu", apps: apps) == .click(target: "the kollast", kind: .click))
        #expect(!Grammar.isRestyle("kliki kollast nuppu"))

        // Low-contrast pairs parse locally so Pilot rejects them fast with a WCAG AA contrast explanation.
        for lowContrast in [
            "make the text yellow on white",
            "make the text dark grey on black",
            "yellow subtitles on white",
            "kollane valgel",
        ] {
            guard case .restyle(let change)? = Grammar.parse(lowContrast, apps: apps) else {
                Issue.record("Expected Grammar to parse \(lowContrast)")
                continue
            }
            guard case .failure = OnScreenTextStyle().applying(change) else {
                Issue.record("Expected WCAG contrast check to reject \(lowContrast)")
                continue
            }
        }
    }

    @Test(arguments: [
        ("make subtitles bigger", TextStyleChange(size: .bigger)),
        ("make the subtitles smaller", TextStyleChange(size: .smaller)),
        ("bigger subtitles", TextStyleChange(size: .bigger)),
        ("smaller subtitles", TextStyleChange(size: .smaller)),
        ("bigger captions", TextStyleChange(size: .bigger)),
        ("smaller captions", TextStyleChange(size: .smaller)),
        ("large subtitles", TextStyleChange(size: .preset(.large))),
        ("small captions", TextStyleChange(size: .preset(.small))),
        ("extra large subtitles", TextStyleChange(size: .preset(.extraLarge))),
        ("subtitles size 22", TextStyleChange(size: .points(22))),
        ("set subtitle size to 18pt", TextStyleChange(size: .points(18))),
        ("use 22pt captions", TextStyleChange(size: .points(22))),
        ("yellow subtitles on black", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black))),
        ("make subtitles yellow on black", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black))),
        ("change caption color to cyan", TextStyleChange(textColor: .set(.cyan))),
        ("white captions on navy", TextStyleChange(textColor: .set(.white), backgroundColor: .set(.navy))),
        ("use yellow subtitles on a black background", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black))),
        ("make the subtitle background navy", TextStyleChange(backgroundColor: .set(.navy))),
        ("yellow subtitles", TextStyleChange(textColor: .set(.yellow))),
        ("make subtitles yellow on black and bigger", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black), size: .bigger)),
        ("reset subtitles", .reset),
        ("reset caption style", .reset),
        ("reset subtitle color", TextStyleChange(textColor: .reset)),
        ("reset caption background", TextStyleChange(backgroundColor: .reset)),
        ("reset subtitle size", TextStyleChange(size: .reset)),
    ])
    func parsesEnglishSubtitleRestyleCommands(request: String, expected: TextStyleChange) {
        #expect(Grammar.parse(request, apps: []) == .restyle(expected), "\(request)")
        #expect(Grammar.isRestyle(request), "\(request)")
    }

    @Test(arguments: [
        // Size
        ("suuremaks", TextStyleChange(size: .bigger)),
        ("tee tekst suuremaks", TextStyleChange(size: .bigger)),
        ("suuremad subtiitrid", TextStyleChange(size: .bigger)),
        ("tee subtiitrid suuremaks", TextStyleChange(size: .bigger)),
        ("suurenda subtiitrite suurust", TextStyleChange(size: .bigger)),
        ("Palun tee subtiitrid suuremaks!", TextStyleChange(size: .bigger)),
        ("Kas saaksid teha teksti suuremaks?", TextStyleChange(size: .bigger)),
        ("väiksemaks", TextStyleChange(size: .smaller)),
        ("tee tekst väiksemaks", TextStyleChange(size: .smaller)),
        ("väiksemad subtiitrid", TextStyleChange(size: .smaller)),
        ("tee subtiitrid väiksemaks", TextStyleChange(size: .smaller)),
        ("suur tekst", TextStyleChange(size: .preset(.large))),
        ("suured subtiitrid", TextStyleChange(size: .preset(.large))),
        ("väike tekst", TextStyleChange(size: .preset(.small))),
        ("väikesed subtiitrid", TextStyleChange(size: .preset(.small))),
        ("väga suured subtiitrid", TextStyleChange(size: .preset(.extraLarge))),
        ("suurus 20", TextStyleChange(size: .points(20))),
        ("subtiitrid suurus 20", TextStyleChange(size: .points(20))),
        ("muuda subtiitrite suurus 22", TextStyleChange(size: .points(22))),
        // Reset
        ("taasta stiil", .reset),
        ("taasta tekst", .reset),
        ("taasta subtiitrid", .reset),
        ("lähtesta stiil", .reset),
        ("taasta taust", TextStyleChange(backgroundColor: .reset)),
        ("taasta suurus", TextStyleChange(size: .reset)),
        // Colors (including -ks translative & -l adessive endings)
        ("kollane mustal", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black))),
        ("kollased subtiitrid mustal", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black))),
        ("kollased subtiitrid mustal taustal", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black))),
        ("kollased subtiitrid musta taustaga", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black))),
        ("valge sinisel", TextStyleChange(textColor: .set(.white), backgroundColor: .set(.blue))),
        ("valge tumesinisel", TextStyleChange(textColor: .set(.white), backgroundColor: .set(.navy))),
        ("roheline mustal", TextStyleChange(textColor: .set(.green), backgroundColor: .set(.black))),
        ("sinine valgel", TextStyleChange(textColor: .set(.blue), backgroundColor: .set(.white))),
        ("muuda tekst kollaseks", TextStyleChange(textColor: .set(.yellow))),
        ("tee subtiitrid kollaseks", TextStyleChange(textColor: .set(.yellow))),
        ("tee tekst punaseks", TextStyleChange(textColor: .set(.red))),
        ("valge punasel", TextStyleChange(textColor: .set(.white), backgroundColor: .set(.red))),
        ("tee tekst roheliseks", TextStyleChange(textColor: .set(.green))),
        ("valge rohelisel", TextStyleChange(textColor: .set(.white), backgroundColor: .set(.green))),
        ("tee tekst siniseks", TextStyleChange(textColor: .set(.blue))),
        ("tee tekst valgeks", TextStyleChange(textColor: .set(.white))),
        ("tee tekst mustaks", TextStyleChange(textColor: .set(.black))),
        ("oranž mustal", TextStyleChange(textColor: .set(.orange), backgroundColor: .set(.black))),
        ("oranz mustal", TextStyleChange(textColor: .set(.orange), backgroundColor: .set(.black))),
        ("tee subtiitrid oranžiks", TextStyleChange(textColor: .set(.orange))),
        ("valge lillal", TextStyleChange(textColor: .set(.white), backgroundColor: .set(.purple))),
        ("muuda tekst lillaks", TextStyleChange(textColor: .set(.purple))),
        ("must roosal", TextStyleChange(textColor: .set(.black), backgroundColor: .set(.pink))),
        ("tee tekst roosaks", TextStyleChange(textColor: .set(.pink))),
        ("valge hallil", TextStyleChange(textColor: .set(.white), backgroundColor: .set(.gray))),
        ("valge tumehallil", TextStyleChange(textColor: .set(.white), backgroundColor: .set(.darkGray))),
        ("muuda tekst tumehalliks", TextStyleChange(textColor: .set(.darkGray))),
        ("tsüaan mustal", TextStyleChange(textColor: .set(.cyan), backgroundColor: .set(.black))),
        ("muuda tekst tsüaaniks", TextStyleChange(textColor: .set(.cyan))),
        ("muuda taust tumesiniseks", TextStyleChange(backgroundColor: .set(.navy))),
        // Two-part Estonian combinations
        ("tee tekst valgeks ja taust tumesiniseks", TextStyleChange(textColor: .set(.white), backgroundColor: .set(.navy))),
        ("kollased subtiitrid mustal ja suuremaks", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black), size: .bigger)),
    ])
    func parsesEstonianRestyleCommands(request: String, expected: TextStyleChange) {
        #expect(Grammar.parse(request, apps: []) == .restyle(expected), "\(request)")
        #expect(Grammar.isRestyle(request), "\(request)")
    }

    @Test func appMatcher() {
        #expect(AppMatcher.match("chrome", in: apps) == "Google Chrome")
        #expect(AppMatcher.match("SAFARI.app", in: apps) == "Safari")
        #expect(AppMatcher.match("calc", in: apps) == "Calculator")
        #expect(AppMatcher.match("super", in: apps) == nil)
        #expect(AppMatcher.match("superdive", in: apps) == "Superdive")
    }

    @Test func stripEditionSuffixRemovesChannelsAndKeepsBaseNames() {
        #expect(AppMatcher.stripEditionSuffix("T3 Code (Nightly)") == "T3 Code")
        #expect(AppMatcher.stripEditionSuffix("T3 Code (Nightly).app") == "T3 Code")
        #expect(AppMatcher.stripEditionSuffix("Arc (Beta)") == "Arc")
        #expect(AppMatcher.stripEditionSuffix("Chrome (Canary)") == "Chrome")
        #expect(AppMatcher.stripEditionSuffix("App (Preview)") == "App")
        #expect(AppMatcher.stripEditionSuffix("App (Dev)") == "App")
        #expect(AppMatcher.stripEditionSuffix("App (Alpha)") == "App")
        #expect(AppMatcher.stripEditionSuffix("App (Insider)") == "App")
        #expect(AppMatcher.stripEditionSuffix("App (Insiders)") == "App")
        #expect(AppMatcher.stripEditionSuffix("App (Staging)") == "App")
        #expect(AppMatcher.stripEditionSuffix("App (Release)") == "App")
        #expect(AppMatcher.stripEditionSuffix("App (Early Access)") == "App")
        #expect(AppMatcher.stripEditionSuffix("Visual Studio Code - Insiders") == "Visual Studio Code")
        #expect(AppMatcher.stripEditionSuffix("Xcode-beta") == "Xcode")
        #expect(AppMatcher.stripEditionSuffix("Google Chrome Canary") == "Google Chrome")
        // Never strips the app's own name or non-separated words.
        #expect(AppMatcher.stripEditionSuffix("Preview") == "Preview")
        #expect(AppMatcher.stripEditionSuffix("Canary Mail") == "Canary Mail")
        #expect(AppMatcher.stripEditionSuffix("WebDev") == "WebDev")
    }

    @Test func openAppMatchesEditionSuffixedAndSpokenDigitVariants() {
        let devApps = ["Google Chrome", "T3 Code (Nightly)", "Xcode", "Visual Studio Code"]
        for request in [
            "open T3 Code",
            "open T 3 Code",
            "open T-3 Code",
            "open T three code",
            "open T3",
            "open T 3",
            "open T three",
            "open t3code",
            "switch to T3 Code",
            "open T3 Code app",
            "open T3 Code again",
            "open the T3 Code app again",
            "can you please open T3 Code",
            "just open T3 Code",
            "try to open T3 Code",
            "try opening T3 Code",
            "open T3 Code, please",
        ] {
            #expect(Grammar.parse(request, apps: devApps) == .openApp("T3 Code (Nightly)"), "\(request)")
        }
        // Ambiguous "code" between T3 Code (Nightly) and Visual Studio Code still goes to the Brain.
        #expect(Grammar.parse("open code", apps: devApps) == nil)
    }

    @Test func exactAppNameBeatsEditionSuffixedAppWhenBothInstalled() {
        let both = ["T3 Code", "T3 Code (Nightly)", "Xcode"]
        #expect(AppMatcher.match("T3 Code", in: both) == "T3 Code")
        #expect(AppMatcher.match("T 3 Code", in: both) == "T3 Code")
        #expect(AppMatcher.match("T-3 Code", in: both) == "T3 Code")
        #expect(AppMatcher.match("T three code", in: both) == "T3 Code")
        #expect(AppMatcher.match("T3 Code Nightly", in: both) == "T3 Code (Nightly)")
        #expect(AppMatcher.match("T 3 Code Nightly", in: both) == "T3 Code (Nightly)")

        // Two different edition-only installs without a base app remain ambiguous.
        let twoEditions = ["T3 Code (Nightly)", "T3 Code (Beta)"]
        #expect(AppMatcher.match("T3 Code", in: twoEditions) == nil)
        #expect(AppMatcher.match("T3 Code Nightly", in: twoEditions) == "T3 Code (Nightly)")
        #expect(AppMatcher.match("T3 Code Beta", in: twoEditions) == "T3 Code (Beta)")
    }

    @Test func spokenDigitsMatchNumberedAppsWithoutBreakingOneNote() {
        let numberedApps = ["OneNote", "1Password", "Alfred 5", "iTerm2"]
        #expect(AppMatcher.match("OneNote", in: numberedApps) == "OneNote")
        #expect(AppMatcher.match("one note", in: numberedApps) == "OneNote")
        #expect(AppMatcher.match("one password", in: numberedApps) == "1Password")
        #expect(AppMatcher.match("alfred five", in: numberedApps) == "Alfred 5")
        #expect(AppMatcher.match("iterm two", in: numberedApps) == "iTerm2")
        // A bare single digit word never spuriously prefix-matches 1Password.
        #expect(AppMatcher.match("one", in: ["1Password", "Safari"]) == nil)
    }

    @Test func curatedAliasesMatchInstalledTargetsOnlyAndPreserveAmbiguity() {
        let suite = [
            "Visual Studio Code", "Google Chrome", "Chrome Remote Desktop", "iTerm2",
            "System Settings", "Calculator", "Finder",
            "Microsoft Teams", "Microsoft Excel", "Microsoft Word", "Microsoft PowerPoint",
        ]
        #expect(AppMatcher.match("vs code", in: suite) == "Visual Studio Code")
        #expect(AppMatcher.match("vscode", in: suite) == "Visual Studio Code")
        #expect(AppMatcher.match("visual studio", in: suite) == "Visual Studio Code")
        #expect(AppMatcher.match("chrome", in: suite) == "Google Chrome")
        #expect(AppMatcher.match("iterm", in: suite) == "iTerm2")
        #expect(AppMatcher.match("iterm", in: ["iTerm", "iTerm2"]) == "iTerm")
        #expect(AppMatcher.match("settings", in: suite) == "System Settings")
        #expect(AppMatcher.match("system preferences", in: suite) == "System Settings")
        #expect(AppMatcher.match("preferences", in: suite) == "System Settings")
        #expect(AppMatcher.match("calc", in: suite) == "Calculator")
        #expect(AppMatcher.match("finder", in: suite) == "Finder")
        #expect(AppMatcher.match("teams", in: suite) == "Microsoft Teams")
        #expect(AppMatcher.match("excel", in: suite) == "Microsoft Excel")
        #expect(AppMatcher.match("word", in: suite) == "Microsoft Word")
        #expect(AppMatcher.match("powerpoint", in: suite) == "Microsoft PowerPoint")
        // Ambiguous vendor name stays nil.
        #expect(AppMatcher.match("microsoft", in: suite) == nil)
        // Aliases never match when the target app is not installed.
        #expect(AppMatcher.match("vs code", in: ["Safari", "Notes"]) == nil)
        #expect(AppMatcher.match("teams", in: ["Safari", "Notes"]) == nil)
    }

    @Test func leadingOpenAppPrefixAndNamedAppSupportEditionStrippedApps() {
        let devApps = ["Google Chrome", "T3 Code (Nightly)", "Xcode", "Visual Studio Code"]
        #expect(Grammar.leadingOpenAppPrefix("open T3 Code and check the build", apps: devApps) == "T3 Code (Nightly)")
        #expect(Grammar.leadingOpenAppPrefix("open the T3 Code app and check the build", apps: devApps) == "T3 Code (Nightly)")
        #expect(Grammar.leadingOpenAppPrefix("can you please open T 3 Code and run tests", apps: devApps) == "T3 Code (Nightly)")
        #expect(Grammar.leadingOpenAppPrefix("open T3 Code, actually open Xcode", apps: devApps) == nil)

        #expect(Grammar.namedApp(in: "in T3 Code, check the build", apps: devApps) == "T3 Code (Nightly)")
        #expect(Grammar.namedApp(in: "check the build in T3 Code", apps: devApps) == "T3 Code (Nightly)")
        #expect(Grammar.namedApp(in: "in T-3 Code, check the build", apps: devApps) == "T3 Code (Nightly)")
        #expect(Grammar.namedApp(in: "in T three code, check the build", apps: devApps) == "T3 Code (Nightly)")
        #expect(Grammar.namedApp(in: "open T3 Code and check the build", apps: devApps) == "T3 Code (Nightly)")
        // Bare open stays foreground.
        #expect(Grammar.namedApp(in: "open T3 Code", apps: devApps) == nil)
        // Exact full name still beats edition-stripped base when both are installed.
        #expect(Grammar.namedApp(in: "in T3 Code, check the build", apps: ["T3 Code", "T3 Code (Nightly)"]) == "T3 Code")
    }

    @Test func spokenFillersAndAgainHandlingStaySafe() {
        #expect(Grammar.parse("can you please open Safari", apps: apps) == .openApp("Safari"))
        #expect(Grammar.parse("just click Send", apps: apps) == .click(target: "the Send", kind: .click))
        #expect(Grammar.parse("try to click Send", apps: apps) == .click(target: "the Send", kind: .click))
        #expect(Grammar.parse("try clicking Send", apps: apps) == .click(target: "the Send", kind: .click))
        // Literal button labels containing "Try Again" stay intact; deictic "again" phrases go to the Brain.
        #expect(Grammar.parse("click Try Again", apps: apps) == .click(target: "the Try Again", kind: .click))
        #expect(Grammar.parse("open it again", apps: apps) == nil)
        #expect(Grammar.parse("click it again", apps: apps) == nil)
        #expect(Grammar.parse("clicking Send didn't work", apps: apps) == nil)
    }

    @Test func appMatcherCandidatesHighlightsGarbledSttMatches() {
        let devApps = ["Google Chrome", "T3 Code (Nightly)", "Xcode", "Visual Studio Code", "Safari", "Calculator"]
        let treeCandidates = AppMatcher.candidates(for: "open tree code", in: devApps)
        #expect(treeCandidates.contains("T3 Code (Nightly)"))
        #expect(treeCandidates.first == "T3 Code (Nightly)")

        let d3Candidates = AppMatcher.candidates(for: "open d3 code", in: devApps)
        #expect(d3Candidates.first == "T3 Code (Nightly)")

        #expect(AppMatcher.candidates(for: "open safary", in: devApps).first == "Safari")
        #expect(AppMatcher.candidates(for: "open caluclator", in: devApps).first == "Calculator")
        #expect(AppMatcher.candidates(for: "scroll down", in: devApps).isEmpty)
        #expect(AppMatcher.candidates(for: "open code", in: devApps, limit: 2).count <= 2)
    }

    @Test func estonianFastPathsAndSpokenDigits() {
        let devApps = apps + ["T3 Code (Nightly)", "1Password", "Alfred 5", "iTerm2"]

        // Open-app variants, fillers, wrappers, aliases, and spoken digits.
        for (request, expected) in [
            ("ava Safari", Command.openApp("Safari")),
            ("palun ava Safari", .openApp("Safari")),
            ("kuule, käivita chrome palun!", .openApp("Google Chrome")),
            ("okei, lülitu rakendusele Notes", .openApp("Notes")),
            ("mine rakendusse Mail", .openApp("Mail")),
            ("too ette Calculator", .openApp("Calculator")),
            ("ava Safari rakendus", .openApp("Safari")),
            ("ava rakendus Safari", .openApp("Safari")),
            ("ava Safari äpp", .openApp("Safari")),
            ("ava äpp Safari", .openApp("Safari")),
            ("kas saad avada Safari?", .openApp("Safari")),
            ("kas saaksid ava Safari", .openApp("Safari")),
            ("proovi ava Safari", .openApp("Safari")),
            ("ava T3 Code", .openApp("T3 Code (Nightly)")),
            ("ava t kolm code", .openApp("T3 Code (Nightly)")),
            ("ava t kolm", .openApp("T3 Code (Nightly)")),
            ("ava T3 Code uuesti", .openApp("T3 Code (Nightly)")),
            ("ava üks password", .openApp("1Password")),
            ("ava alfred viis", .openApp("Alfred 5")),
            ("ava iterm kaks", .openApp("iTerm2")),
            ("ava süsteemisätted", .openApp("System Settings")),
            ("ava sätted", .openApp("System Settings")),
            ("ava seaded", .openApp("System Settings")),
            // Click / double-click / right-click & key press
            ("vajuta Saada", .click(target: "the Saada", kind: .click)),
            ("kliki Compose", .click(target: "the Compose", kind: .click)),
            ("klõpsa Compose", .click(target: "the Compose", kind: .click)),
            ("puuduta Saada", .click(target: "the Saada", kind: .click)),
            ("vali Seaded", .click(target: "the Seaded", kind: .click)),
            ("vajuta Saada nuppu", .click(target: "the Saada", kind: .click)),
            ("kliki Saada nupule", .click(target: "the Saada", kind: .click)),
            ("kliki nupule Saada", .click(target: "the Saada", kind: .click)),
            ("vajuta nuppu Saada", .click(target: "the Saada", kind: .click)),
            ("kliki Saada peale", .click(target: "the Saada", kind: .click)),
            ("kliki Saada nupu peale", .click(target: "the Saada", kind: .click)),
            ("topeltkliki Foto", .click(target: "the Foto", kind: .doubleClick)),
            ("topeltklõpsa Foto peale", .click(target: "the Foto", kind: .doubleClick)),
            ("paremkliki Fail", .click(target: "the Fail", kind: .rightClick)),
            ("paremklõpsa Fail peale", .click(target: "the Fail", kind: .rightClick)),
            ("vajuta Enter", .keys(KeyChord(key: "return"))),
            ("vajuta command n", .keys(KeyChord(modifiers: [.command], key: "n"))),
            // Scroll
            ("keri alla", .scroll(.down)),
            ("skrolli alla", .scroll(.down)),
            ("keri üles", .scroll(.up)),
            ("skrolli üles", .scroll(.up)),
            ("keri algusesse", .scroll(.top)),
            ("keri üles välja", .scroll(.top)),
            ("keri lõppu", .scroll(.bottom)),
            ("keri alla välja", .scroll(.bottom)),
            // Point
            ("kus on Saada?", .point("the Saada")),
            ("näita mulle Ekspordi", .point("the Ekspordi")),
            ("osuta Saada", .point("the Saada")),
            ("osuta Saada peale", .point("the Saada")),
            // Typed text (preserves case)
            ("kirjuta: Tere Maailm!", .type("Tere Maailm!")),
            ("trüki: Hello 123", .type("Hello 123")),
            ("sisesta: Kasutaja", .type("Kasutaja")),
            ("kirjuta \"Tere\"", .type("Tere")),
            // English targets starting with "See" / "Seal" stay non-deictic.
            ("click See More", .click(target: "the See More", kind: .click)),
            ("click Seal Envelope", .click(target: "the Seal Envelope", kind: .click)),
        ] {
            #expect(Grammar.parse(request, apps: devApps) == expected, "\(request)")
        }

        // Compound, deictic, teach, and freeform Estonian requests stay with the Brain.
        for request in [
            "ava Mail ja kirjuta Siimule",
            "ava Safari ning võrdle hindu",
            "ava Notes ja siis kirjuta tekst",
            "kliki seda",
            "kliki see",
            "kliki sellele",
            "kliki selle peale",
            "kliki seda nuppu",
            "vajuta sellele nupule",
            "kliki sinna",
            "kliki seal",
            "kliki siia",
            "vali neid",
            "ava see",
            "vajuta nuppu",
            "näita mulle kuidas saata kirja",
            "kirjuta Siimule e-mail",
            "sisesta oma parool",
        ] {
            #expect(Grammar.parse(request, apps: devApps) == nil, "\(request)")
        }

        // Leading open_app speculation on Estonian compound requests.
        #expect(Grammar.leadingOpenAppPrefix("ava Mail ja kirjuta Siimule", apps: devApps) == "Mail")
        #expect(Grammar.leadingOpenAppPrefix("ava T3 Code äpp ja siis käivita testid", apps: devApps) == "T3 Code (Nightly)")
        #expect(Grammar.leadingOpenAppPrefix("käivita rakendus Safari ning otsi ilma", apps: devApps) == "Safari")
        #expect(Grammar.leadingOpenAppPrefix("ava t kolm code ja tee korda", apps: devApps) == "T3 Code (Nightly)")
    }

    @Test func politeFillersBeforeTypedTextPreserveCase() {
        for (request, expected) in [
            ("please type hello world", "hello world"),
            ("Please type Hello World", "Hello World"),
            ("can you type Running Late", "Running Late"),
            ("could you type \"Hello, World\"", "Hello, World"),
            ("Superdive, type: See you at Five", "See you at Five"),
            ("Hey Superdive, please type: Q3 Budget", "Q3 Budget"),
            ("Palun kirjuta: Tere Maailm!", "Tere Maailm!"),
            ("Palun trüki: Hello 123", "Hello 123"),
        ] {
            #expect(Grammar.parse(request, apps: apps) == .type(expected), "\(request)")
        }
        // Unquoted "write" remains a Brain task even with polite fillers.
        #expect(Grammar.parse("please write an email to Anna", apps: apps) == nil)
        #expect(Grammar.parse("can you type", apps: apps) == nil)
    }

    @Test func expandedUniversalShortcutsAndNavigationFastPaths() {
        for (request, chord) in [
            ("find", "cmd+f"),
            ("find on page", "cmd+f"),
            ("close window", "cmd+w"),
            ("close this window", "cmd+w"),
            ("open settings", "cmd+,"),
            ("open preferences", "cmd+,"),
            ("print", "cmd+p"),
            ("bold", "cmd+b"),
            ("italic", "cmd+i"),
            ("underline", "cmd+u"),
            ("full screen", "ctrl+cmd+f"),
            ("toggle fullscreen", "ctrl+cmd+f"),
            ("next window", "cmd+`"),
            ("switch window", "cmd+`"),
            ("escape", "escape"),
            ("return", "return"),
            ("enter", "return"),
            ("tab", "tab"),
            ("space", "space"),
            ("backspace", "delete"),
            ("page up", "pageup"),
            ("page down", "pagedown"),
            // Estonian universal shortcuts
            ("kopeeri", "cmd+c"),
            ("kleebi", "cmd+v"),
            ("lõika", "cmd+x"),
            ("võta tagasi", "cmd+z"),
            ("salvesta", "cmd+s"),
            ("uus vaheleht", "cmd+t"),
            ("sulge vaheleht", "cmd+w"),
            ("värskenda", "cmd+r"),
            ("lae uuesti", "cmd+r"),
            ("vali kõik", "cmd+a"),
            ("suumi sisse", "cmd+="),
            ("suumi välja", "cmd+-"),
            ("otsi", "cmd+f"),
            ("sulge aken", "cmd+w"),
        ] {
            #expect(Grammar.parse(request, apps: apps) == .keys(KeyChord(parsing: chord)!), "\(request)")
            #expect(Grammar.isFastCommand(request), "\(request) should be a fast command")
        }

        // Expanded app focus/switch/show/return verbs and click/pick/press/scroll phrasings.
        for (request, expected) in [
            ("focus Safari", Command.openApp("Safari")),
            ("show Mail", .openApp("Mail")),
            ("back to Notes", .openApp("Notes")),
            ("return to Safari", .openApp("Safari")),
            ("press Continue", .click(target: "the Continue", kind: .click)),
            ("pick Dark Mode", .click(target: "the Dark Mode", kind: .click)),
            ("go up", .scroll(.up)),
            ("go down", .scroll(.down)),
            ("back to top", .scroll(.top)),
            ("top of the page", .scroll(.top)),
            ("bottom of the page", .scroll(.bottom)),
            ("scroll down more", .scroll(.down)),
            ("scroll up more", .scroll(.up)),
            // Preserved disambiguations
            ("focus address bar", .keys(KeyChord(modifiers: [.command], key: "l"))),
            ("open system settings", .openApp("System Settings")),
            ("show me Export", .point("the Export")),
            ("vali Seaded", .click(target: "the Seaded", kind: .click)),
        ] {
            #expect(Grammar.parse(request, apps: apps) == expected, "\(request)")
        }

        // Safety & Brain fallbacks preserved.
        for request in [
            "show me how to add a mask",
            "hide this window",
            "quit",
            "quit Safari",
            "press cmd+banana",
            "press it",
            "make the text bold",
            "find the invoice PDF in Finder",
        ] {
            #expect(Grammar.parse(request, apps: apps) == nil, "\(request)")
        }

        #expect(Grammar.isFastCommand("scroll down"))
        #expect(Grammar.isFastCommand("keri alla"))
        #expect(Grammar.isFastCommand("press command s"))
        #expect(Grammar.isFastCommand("clear drawings"))
        #expect(!Grammar.isFastCommand("open Safari"))
        #expect(!Grammar.isFastCommand("click Send"))
        #expect(!Grammar.isFastCommand("search YouTube for jazz"))
    }

    @Test func estonianSpokenControlAndRouterShortlisting() {
        for stop in ["peata", "stopp", "katkesta", "lõpeta", "tühista", "seis",
                     "ära tee", "jäta pooleli", "unusta ära",
                     "ei, peata see palun", "kuule, lõpeta kohe", "oota, peata"] {
            #expect(SpokenControl.parse(stop) == .stop, "\(stop)")
        }
        for pause in ["oota", "paus", "hoia", "üks hetk", "hetkeks", "oota hetk",
                      "üks sekund", "oota korra", "üks moment", "palun oota korra"] {
            #expect(SpokenControl.parse(pause) == .pause, "\(pause)")
        }
        for resume in ["jätka", "mine edasi", "lase edasi", "tee edasi",
                       "okei, jätka palun", "kuule, mine edasi kohe"] {
            #expect(SpokenControl.parse(resume) == .resume, "\(resume)")
        }
        for nonControl in ["peata muusika", "oota kuni leht laeb", "jätka kirjutamist",
                           "ei", "palun", "okei", "see"] {
            #expect(SpokenControl.parse(nonControl) == nil, "\(nonControl)")
        }

        var catalog = ["Safari", "Mail", "Messages", "Notes", "Finder", "Calendar", "Slack", "Terminal"]
        catalog += (0..<130).map { String(format: "Installed App %03d", $0) }
        catalog += ["Visual Studio Code", "1Password", "T3 Code (Nightly)"]

        let t3Shortlist = JevReflexes.shortlistApps(for: "ava t kolm code", apps: catalog)
        #expect(t3Shortlist.first == "T3 Code (Nightly)")
        let onePassShortlist = JevReflexes.shortlistApps(for: "ava üks password", apps: catalog)
        #expect(onePassShortlist.first == "1Password")
        let clickShortlist = JevReflexes.shortlistApps(for: "kliki saada", apps: catalog)
        #expect(Array(clickShortlist.prefix(8)) == Array(catalog.prefix(8)))
    }
}

@Suite struct GroundingTests {
    let frame = Frame(sequence: 1, capturedAt: .now, image: Data(), format: .jpeg, pixelSize: CGSize(width: 1024, height: 662),
                      displayFrame: CGRect(x: 1512, y: 0, width: 1512, height: 982))

    @Test func boxMapsToGlobalPointsOnASecondDisplay() {
        let rect = Grounding.rect(of: JevBox(top: 0.5, bottom: 0.6, left: 0.25, right: 0.5), in: frame)
        #expect(abs(rect.minX - (1512 + 378)) < 0.001)
        #expect(abs(rect.minY - 491) < 0.001)
        #expect(abs(rect.width - 378) < 0.001)
        #expect(abs(rect.height - 98.2) < 0.001)
    }

    @Test func brainFractionsMapThroughTheDisplayFrame() {
        #expect(Grounding.point(fraction: [0.5, 0.25], in: frame) == CGPoint(x: 1512 + 756, y: 245.5))
        // A point becomes a 24 pt square around it; a box maps like a Jev box.
        #expect(Grounding.rect(fractions: [0.5, 0.25], in: frame) == CGRect(x: 1512 + 744, y: 233.5, width: 24, height: 24))
        #expect(Grounding.rect(fractions: [0.25, 0.5, 0.5, 0.6], in: frame)
            == Grounding.rect(of: JevBox(top: 0.5, bottom: 0.6, left: 0.25, right: 0.5), in: frame))
        // Anything but 2 or 4 values is nil, never an out-of-range crash.
        #expect(Grounding.point(fraction: [0.5], in: frame) == nil)
        #expect(Grounding.rect(fractions: [], in: frame) == nil)
        #expect(Grounding.rect(fractions: [0.1, 0.2, 0.3], in: frame) == nil)
    }

    @Test func aFractionOfOneStaysOnTheDisplay() {
        // The display's far edge is the first point of the one beside it; a box still reaches it.
        let corner = Grounding.point(fraction: [1, 1], in: frame)
        #expect(corner.map { frame.displayFrame.contains($0) } == true)
        #expect(Grounding.rect(fractions: [0.5, 0.5, 1, 1], in: frame)?.maxX == frame.displayFrame.maxX)
    }

    @Test func clampsOutOfRangeEdges() {
        let rect = Grounding.rect(of: JevBox(top: -0.1, bottom: 0.1, left: 0.9, right: 1.2), in: frame)
        #expect(rect.minY == 0)
        #expect(rect.maxX == frame.displayFrame.maxX)
    }

    @Test func acceptsElementsNearTheBoxSizeAndRejectsContainers() {
        let box = CGRect(x: 100, y: 100, width: 40, height: 20)
        #expect(Grounding.accepts(button(1, "OK", CGRect(x: 95, y: 95, width: 60, height: 30)), for: box))
        // A 16×16 checkbox around a quantised box still passes thanks to the floor.
        #expect(Grounding.accepts(button(2, "", CGRect(x: 112, y: 102, width: 16, height: 16)), for: box))
        #expect(!Grounding.accepts(button(3, "Window", CGRect(x: 0, y: 0, width: 800, height: 600)), for: box))
        #expect(!Grounding.accepts(button(4, "Far", CGRect(x: 300, y: 300, width: 40, height: 20)), for: box))
    }

    @Test func refineRegionStaysOnTheDisplay() {
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let region = Grounding.refineRegion(around: CGRect(x: 2, y: 2, width: 10, height: 10), display: display)
        #expect(region.minX == 0 && region.minY == 0)
        #expect(region.width == 160 && region.height == 160)
        #expect(Grounding.needsRefine(JevBox(top: 0, bottom: 0.02, left: 0, right: 0.2), below: 0.03))
        #expect(!Grounding.needsRefine(JevBox(top: 0, bottom: 0.05, left: 0, right: 0.2), below: 0.03))
    }

    @Test func labelCorrectionPicksTheNeighbourThatFits() {
        let three = button(3, "3", CGRect(x: 257, y: 824, width: 48, height: 48))
        let two = button(2, "2", CGRect(x: 203, y: 824, width: 48, height: 48))
        let one = button(1, "1", CGRect(x: 149, y: 824, width: 48, height: 48))
        let box = CGRect(x: 250, y: 820, width: 40, height: 40)
        let fixed = Grounding.labelCorrection(for: three, target: "the 2 key on the Calculator keypad", box: box, nearby: [one, two, three])
        #expect(fixed == two)
        // A hit whose label fits stays put.
        let multiply = button(9, "Multiply", CGRect(x: 311, y: 716, width: 48, height: 48))
        #expect(Grounding.labelCorrection(for: multiply, target: "the orange multiply key with × symbol", box: box, nearby: [two]) == nil)
        // The window around the keys never wins, even when its label fits ("Calculator").
        let window = UIElement(id: 7, role: "AXGroup", label: "Calculator", frame: CGRect(x: 48, y: 213, width: 230, height: 498))
        #expect(Grounding.labelCorrection(for: three, target: "the grey C key on the Calculator keypad", box: box, nearby: [window]) == nil)
        // Nothing nearby fits: keep the hit.
        #expect(Grounding.labelCorrection(for: three, target: "the 8 key", box: box, nearby: [one, two]) == nil)
    }

    @Test func landmarksDontCount() {
        #expect(Grounding.head(of: "the orange multiply (×) button on the right side, below the divide button") == "the orange multiply (×) button")
        #expect(!Grounding.label("Divide", fits: "the orange multiply button below the divide button"))
        #expect(Grounding.label("Multiply", fits: "the orange multiply button below the divide button"))
    }

    @Test func labelFits() {
        #expect(Grounding.label("Multiply", fits: "the orange multiply key with × symbol"))
        #expect(Grounding.label("2", fits: "Click the 2 key"))
        #expect(!Grounding.label("3", fits: "Click the 2 key"))
        #expect(!Grounding.label("Search threads", fits: "the Search field in the left sidebar"))
        #expect(!Grounding.label(nil, fits: "anything"))
    }

    @Test func regionWords() {
        let display = CGRect(x: 0, y: 0, width: 900, height: 900)
        #expect(Grounding.region(of: CGRect(x: 10, y: 10, width: 10, height: 10), in: display) == "top left")
        #expect(Grounding.region(of: CGRect(x: 440, y: 440, width: 10, height: 10), in: display) == "centre")
        #expect(Grounding.region(of: CGRect(x: 800, y: 800, width: 10, height: 10), in: display) == "bottom right")
    }

    @Test(arguments: [("Send", true), ("Delete Forever", true), ("Reply All", true), ("Sender details", false),
                      ("Compose", false), (nil, false), ("Empty Trash", true), ("Postpone", false),
                      ("Restart…", true), ("Shut Down…", true), ("Log Out Jane Appleseed…", true), ("Shut", false), ("Scroll Down", false),
                      ("Log In", false), ("Login", false), ("Zoom Out", false), ("Restarted 5 minutes ago", false)])
    func riskWords(label: String?, risky: Bool) {
        #expect(RiskWords.isRisky(label) == risky)
    }
}

@Suite struct FollowUpFastPathTests {
    @Test func fastSentStatusQueryMatchesUnambiguousQueriesOnly() {
        for query in [
            "is it sent",
            "Is it sent?",
            "did it send?",
            "did you send it?",
            "did that send",
            "was it sent?",
            "has it been sent?",
            "please is it sent?",
            "kas see saadeti?",
            "kas saatsid ära",
            "kas see on saadetud?",
        ] {
            #expect(FollowUpAnswerer.fastSentStatusQuery(query), "\(query)")
        }

        for nonQuery in [
            "",
            "send it",
            "actually send it now",
            "send it again to Mark",
            "is it sent? if not, send it",
            "is it sent and can you close Mail",
            "think hard: is it sent?",
            "what's the subject?",
            "open Mail",
        ] {
            #expect(!FollowUpAnswerer.fastSentStatusQuery(nonQuery), "\(nonQuery)")
        }
    }

    @Test func mightBeFollowUpSkipsOrdinaryImperativesAndKeepsQuestionsAndRecallCues() {
        for followUp in [
            "is it sent?",
            "did it send",
            "was that email sent",
            "has it been sent",
            "have you finished",
            "what's the subject",
            "who did you address it to",
            "where did you save it",
            "which one did you pick",
            "how did that go",
            "can you repeat that",
            "could you read that back",
            "tell me what you wrote",
            "repeat the reply",
            "read the subject",
            "show the recipient",
            "kas see saadeti",
            "mis oli teema",
            "kes sai kirja",
            "kus see oli",
            "kuidas läks",
            "the subject line",
            "what you typed",
            "check if done?",
        ] {
            #expect(FollowUpAnswerer.mightBeFollowUp(followUp), "\(followUp)")
        }

        for imperative in [
            "",
            "search YouTube for jazz",
            "write an email to Anna",
            "open Safari and check the weather",
            "make it shorter",
            "add a sign-off",
            "delete that draft",
            "check my calendar for tomorrow",
            "summarize the webpage in Safari",
            "find the invoice PDF in Finder",
            "scroll down",
        ] {
            #expect(!FollowUpAnswerer.mightBeFollowUp(imperative), "\(imperative)")
        }
    }
}
