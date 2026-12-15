import CoreGraphics
import Foundation
import Testing
@testable import SkycloneCore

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
    ])
    func parses(request: String, expected: Command) {
        #expect(Grammar.parse(request, apps: apps) == expected)
    }

    @Test(arguments: [
        "email Anna that I'm running late",
        "open mail and write to Anna",
        "write an email to Anna",
        "open superstition",          // no such app
        "show me how to add a mask",  // teach: Brain
        "what's on my calendar",
        "press the button then wait",
        "open super",                 // ambiguous: Superscribe / Superdive
    ])
    func leavesTheRestToTheBrain(request: String) {
        #expect(Grammar.parse(request, apps: apps) == nil)
    }

    @Test func pressTheNamedControlClicksIt() {
        #expect(Grammar.parse("press the Continue button", apps: apps) == .click(target: "the Continue button", kind: .click))
    }

    @Test func appMatcher() {
        #expect(AppMatcher.match("chrome", in: apps) == "Google Chrome")
        #expect(AppMatcher.match("SAFARI.app", in: apps) == "Safari")
        #expect(AppMatcher.match("calc", in: apps) == "Calculator")
        #expect(AppMatcher.match("super", in: apps) == nil)
        #expect(AppMatcher.match("superdive", in: apps) == "Superdive")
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

    @Test func regionWords() {
        let display = CGRect(x: 0, y: 0, width: 900, height: 900)
        #expect(Grounding.region(of: CGRect(x: 10, y: 10, width: 10, height: 10), in: display) == "top left")
        #expect(Grounding.region(of: CGRect(x: 440, y: 440, width: 10, height: 10), in: display) == "centre")
        #expect(Grounding.region(of: CGRect(x: 800, y: 800, width: 10, height: 10), in: display) == "bottom right")
    }

    @Test(arguments: [("Send", true), ("Delete Forever", true), ("Reply All", true), ("Sender details", false),
                      ("Compose", false), (nil, false), ("Empty Trash", true), ("Postpone", false)])
    func riskWords(label: String?, risky: Bool) {
        #expect(RiskWords.isRisky(label) == risky)
    }
}
