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
        "what's on my calendar",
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
        ] {
            #expect(Grammar.parse(invalid, apps: apps) == nil, "\(invalid)")
        }

        // Low-contrast pairs parse locally so Pilot rejects them fast with a WCAG AA contrast explanation.
        for lowContrast in ["make the text yellow on white", "make the text dark grey on black"] {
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
                      ("Compose", false), (nil, false), ("Empty Trash", true), ("Postpone", false)])
    func riskWords(label: String?, risky: Bool) {
        #expect(RiskWords.isRisky(label) == risky)
    }
}
