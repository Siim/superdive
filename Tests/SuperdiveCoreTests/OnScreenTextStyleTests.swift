import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct WCAGContrastTests {
    @Test func relativeLuminanceMatchesWCAGSpec() {
        #expect(abs(WCAGContrast.relativeLuminance(of: .black) - 0.0) < 1e-9)
        #expect(abs(WCAGContrast.relativeLuminance(of: .white) - 1.0) < 1e-9)
        // Primary sRGB channel weights: 0.2126 R + 0.7152 G + 0.0722 B.
        #expect(abs(WCAGContrast.relativeLuminance(of: StyleColor(red: 1, green: 0, blue: 0)) - 0.2126) < 1e-9)
        #expect(abs(WCAGContrast.relativeLuminance(of: StyleColor(red: 0, green: 1, blue: 0)) - 0.7152) < 1e-9)
        #expect(abs(WCAGContrast.relativeLuminance(of: StyleColor(red: 0, green: 0, blue: 1)) - 0.0722) < 1e-9)
        // Piecewise linearization across the 0.04045 sRGB threshold.
        #expect(abs(WCAGContrast.linearize(0.03) - (0.03 / 12.92)) < 1e-9)
        #expect(abs(WCAGContrast.linearize(0.5) - pow((0.5 + 0.055) / 1.055, 2.4)) < 1e-9)
    }

    @Test func contrastRatiosAndWCAGAAThreshold() throws {
        // Extremes and identity.
        #expect(abs(WCAGContrast.ratio(between: .white, and: .black) - 21.0) < 1e-6)
        #expect(abs(WCAGContrast.ratio(between: .yellow, and: .yellow) - 1.0) < 1e-6)
        // Symmetry.
        #expect(abs(WCAGContrast.ratio(between: .yellow, and: .black) - WCAGContrast.ratio(between: .black, and: .yellow)) < 1e-9)

        // Known high-contrast pairs pass >= 4.5:1.
        let yellowOnBlack = WCAGContrast.ratio(between: .yellow, and: .black)
        #expect(abs(yellowOnBlack - 19.556) < 0.02)
        #expect(WCAGContrast.meetsAA(.yellow, .black))

        let whiteOnNavy = WCAGContrast.ratio(between: .white, and: .navy)
        #expect(whiteOnNavy > 16.0)
        #expect(WCAGContrast.meetsAA(.white, .navy))

        // Known low-contrast pairs fail < 4.5:1.
        let yellowOnWhite = WCAGContrast.ratio(between: .yellow, and: .white)
        #expect(abs(yellowOnWhite - 1.074) < 0.02)
        #expect(!WCAGContrast.meetsAA(.yellow, .white))

        let darkGreyOnBlack = WCAGContrast.ratio(between: .darkGray, and: .black)
        #expect(darkGreyOnBlack < 2.0)
        #expect(!WCAGContrast.meetsAA(.darkGray, .black))

        // Exact WCAG AA 4.5:1 boundary on white: #767676 passes (~4.54:1), #777777 fails (~4.48:1).
        let passEdge = try #require(StyleColor(hex: "#767676"))
        let failEdge = try #require(StyleColor(hex: "#777777"))
        #expect(WCAGContrast.meetsAA(passEdge, .white))
        #expect(!WCAGContrast.meetsAA(failEdge, .white))
    }

    @Test func bestReadableTextColorAlwaysMeetsWCAGAA() {
        // Sweep luminance values including the theoretical worst-case midpoint (~0.179 relative luminance).
        for step in 0...50 {
            let v = Double(step) / 50.0
            let background = StyleColor(red: v, green: v, blue: v)
            let ink = WCAGContrast.bestReadableTextColor(on: background)
            #expect(WCAGContrast.ratio(between: ink, and: background) >= WCAGContrast.minimumRatio,
                    "gray \(v) should always achieve >= 4.5:1")
        }
        for preset in StyleColor.backgroundPresets + StyleColor.textPresets {
            let ink = WCAGContrast.bestReadableTextColor(on: preset)
            #expect(WCAGContrast.meetsAA(ink, preset), "\(preset.displayName)")
        }
    }
}

@Suite struct OnScreenTextStyleTests {
    @Test func colorParsingNamedHexRGBAndInvalid() {
        #expect(StyleColor(parsing: "yellow") == .yellow)
        #expect(StyleColor(parsing: "Dark Grey") == .darkGray)
        #expect(StyleColor(parsing: "dark-gray") == .darkGray)
        #expect(StyleColor(parsing: "navy") == .navy)
        #expect(StyleColor(parsing: "#ff0")?.hexString == "#FFFF00")
        #expect(StyleColor(parsing: "#001f3f")?.hexString == "#001F3F")
        #expect(StyleColor(parsing: "rgb(255, 255, 0)")?.hexString == "#FFFF00")
        #expect(StyleColor(parsing: "unicorn") == nil)
        #expect(StyleColor(parsing: "#GGGGGG") == nil)
        #expect(StyleColor(parsing: "rgb(300, 0, 0)") == nil)
        #expect(StyleColor(parsing: "") == nil)
    }

    @Test func applyingEnforcesMinimumWCAGContrast() throws {
        let initial = OnScreenTextStyle()

        // High-contrast pair succeeds.
        let yellowOnBlack = try initial.applying(
            TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black))
        ).get()
        #expect(yellowOnBlack.textColor == .yellow)
        #expect(yellowOnBlack.backgroundColor == .black)
        #expect(yellowOnBlack.meetsContrastRequirement)

        // Low-contrast pairs are rejected with a clear explanation.
        let lowPairs: [(StyleColor, StyleColor)] = [(.yellow, .white), (.darkGray, .black), (.navy, .black)]
        for (fg, bg) in lowPairs {
            let result = initial.applying(TextStyleChange(textColor: .set(fg), backgroundColor: .set(bg)))
            guard case .failure(let error) = result else {
                Issue.record("Expected low contrast failure for \(fg.displayName) on \(bg.displayName)")
                continue
            }
            #expect(error.description.contains("4.5:1"))
            #expect(error.description.contains("too little contrast"))
        }

        // Dark text on default dark HUD background is rejected.
        let darkOnDefault = initial.applying(TextStyleChange(textColor: .set(.black)))
        guard case .failure = darkOnDefault else {
            Issue.record("Expected black text on dark default HUD to fail contrast")
            return
        }

        // Light background with default (nil) text color auto-selects readable black text.
        let whiteBg = try initial.applying(TextStyleChange(backgroundColor: .set(.white))).get()
        #expect(whiteBg.textColor == nil)
        #expect(whiteBg.backgroundColor == .white)
        #expect(whiteBg.effectiveTextColor == .black)
        #expect(whiteBg.meetsContrastRequirement)

        // Changing background to white when yellow text is already pinned is rejected.
        let conflict = yellowOnBlack.applying(TextStyleChange(backgroundColor: .set(.white)))
        guard case .failure = conflict else {
            Issue.record("Expected white background with pinned yellow text to fail contrast")
            return
        }
    }

    @Test func resolvedSafetyNetGuaranteesReadableTextEvenIfForcedLowContrast() {
        let illegible = OnScreenTextStyle(textColor: .yellow, backgroundColor: .white)
        #expect(!illegible.meetsContrastRequirement)
        let resolved = illegible.resolved()
        #expect(resolved.adjustedForContrast)
        #expect(resolved.contrastRatio >= WCAGContrast.minimumRatio)
        #expect(resolved.textColor == .black)
        #expect(illegible.ensuringReadableContrast().meetsContrastRequirement)
    }

    @Test func fontSizeClampsSafelyAndStepsCorrectly() throws {
        #expect(OnScreenTextStyle(fontSize: 4).fontSize == OnScreenTextStyle.minFontSize)
        #expect(OnScreenTextStyle(fontSize: 80).fontSize == OnScreenTextStyle.maxFontSize)
        #expect(OnScreenTextStyle(fontSize: .nan).fontSize == nil)
        #expect(OnScreenTextStyle(fontSize: .infinity).fontSize == nil)

        let bigger = try OnScreenTextStyle().applying(TextStyleChange(size: .bigger)).get()
        #expect(bigger.fontSize == 17)
        let biggerAgain = try bigger.applying(TextStyleChange(size: .bigger)).get()
        #expect(biggerAgain.fontSize == 20)
        let smaller = try OnScreenTextStyle().applying(TextStyleChange(size: .smaller)).get()
        #expect(smaller.fontSize == 11)
        let clampedLow = try smaller.applying(TextStyleChange(size: .smaller)).get()
        #expect(clampedLow.fontSize == 11)
        let clampedHigh = try OnScreenTextStyle(fontSize: 31).applying(TextStyleChange(size: .bigger)).get()
        #expect(clampedHigh.fontSize == 32)
        let large = try OnScreenTextStyle().applying(TextStyleChange(size: .preset(.large))).get()
        #expect(large.fontSize == 18)
        let reset = try large.applying(.reset).get()
        #expect(reset.isDefault)
    }

    @Test func changeSpecParsingAndRoundTrip() throws {
        let specs: [(String, TextStyleChange)] = [
            ("yellow on black", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black))),
            ("white on #001f3f, large", TextStyleChange(textColor: .set(.white), backgroundColor: .set(try #require(StyleColor(hex: "#001F3F"))), size: .preset(.large))),
            ("text=yellow background=navy size=20", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.navy), size: .points(20))),
            (#"{"textColor":"yellow","backgroundColor":"black","fontSize":18}"#, TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black), size: .points(18))),
            ("bigger", TextStyleChange(size: .bigger)),
            ("smaller", TextStyleChange(size: .smaller)),
            ("reset", .reset),
        ]
        for (input, expected) in specs {
            let parsed = try #require(TextStyleChange.parse(input), "\(input)")
            #expect(parsed == expected, "\(input)")
            #expect(TextStyleChange.parse(parsed.canonicalSpec) == parsed, "round-trip \(parsed.canonicalSpec)")
        }
        #expect(TextStyleChange.parse("unicorn on rainbow") == nil)
        #expect(TextStyleChange.parse("") == nil)
    }

    @Test func codableRoundTripAndBackwardCompatibility() throws {
        let style = OnScreenTextStyle(textColor: .yellow, backgroundColor: .navy, fontSize: 20)
        let encoded = try JSONEncoder().encode(style)
        let decoded = try JSONDecoder().decode(OnScreenTextStyle.self, from: encoded)
        #expect(decoded == style)

        // Empty JSON decodes cleanly to all defaults.
        let empty = try JSONDecoder().decode(OnScreenTextStyle.self, from: Data("{}".utf8))
        #expect(empty == OnScreenTextStyle())
        #expect(empty.isDefault)

        // Out-of-range font sizes are clamped on decode.
        let huge = try JSONDecoder().decode(OnScreenTextStyle.self, from: Data(#"{"fontSize": 200}"#.utf8))
        #expect(huge.fontSize == OnScreenTextStyle.maxFontSize)
        let tiny = try JSONDecoder().decode(OnScreenTextStyle.self, from: Data(#"{"fontSize": 2}"#.utf8))
        #expect(tiny.fontSize == OnScreenTextStyle.minFontSize)
    }

    @Test func planValidationChecksRestyleSteps() throws {
        let valid = try Plan(steps: [Step(kind: .restyle, text: "yellow on black")]).validated(maxSteps: 25)
        #expect(valid.steps[0].kind == .restyle)
        #expect(throws: PlanError.missingField(step: 0, field: "text")) {
            try Plan(steps: [Step(kind: .restyle)]).validated(maxSteps: 25)
        }
        #expect(throws: PlanError.badStyle(step: 0, style: "unicorn on rainbow")) {
            try Plan(steps: [Step(kind: .restyle, text: "unicorn on rainbow")]).validated(maxSteps: 25)
        }
    }
}

@Suite struct PilotRestyleTests {
    @Test func grammarRestyleAppliesDirectlyWithZeroHandsEyesOrBrainCalls() async {
        let rig = PilotRig()
        let outcome = await rig.run("make the text yellow on black")
        #expect(outcome == .done("Updated on-screen text to yellow on black."))
        #expect(await rig.pilot.textStyle == OnScreenTextStyle(textColor: .yellow, backgroundColor: .black))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.eyes.observeCount.get() == 0)
        #expect(rig.brain.requests.get().isEmpty)
        #expect(rig.reflexes.routeCalls.get() == 0)
        #expect(rig.events.get().contains(.textStyle(OnScreenTextStyle(textColor: .yellow, backgroundColor: .black))))

        // Follow-up size increase builds on the active style, still with zero Hands actions.
        let bigger = await rig.run("make the text bigger")
        #expect(bigger == .done("Updated on-screen text to 17 pt."))
        #expect(await rig.pilot.textStyle == OnScreenTextStyle(textColor: .yellow, backgroundColor: .black, fontSize: 17))
        #expect(rig.hands.actions.get().isEmpty)

        // Reset restores all defaults.
        let reset = await rig.run("reset text style")
        #expect(reset == .done("Reset on-screen text style to defaults."))
        #expect(await rig.pilot.textStyle == OnScreenTextStyle())
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.events.get().contains(.textStyle(OnScreenTextStyle())))
    }

    @Test func grammarLowContrastIsRejectedWithoutChangingStyleOrActing() async {
        let rig = PilotRig()
        let initial = OnScreenTextStyle(textColor: .white, backgroundColor: .navy)
        await rig.pilot.update(textStyle: initial)

        let outcome = await rig.run("make the text yellow on white")
        guard case .done(let reply?) = outcome else {
            Issue.record("Expected .done with explanation, got \(outcome)")
            return
        }
        #expect(reply.contains("too little contrast"))
        #expect(reply.contains("4.5:1"))
        #expect(await rig.pilot.textStyle == initial)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().isEmpty)
        #expect(!rig.events.get().contains { if case .textStyle = $0 { return true }; return false })
    }

    @Test func brainRestyleStepAppliesWithZeroHandsActions() async {
        let plan = Plan(
            reply: "Switched replies to large white text on navy.",
            steps: [Step(kind: .restyle, text: "white on navy, large")]
        )
        let rig = PilotRig(plans: [plan])
        let outcome = await rig.run("my eyes are tired, make your replies easier to read")
        #expect(outcome == .done("Switched replies to large white text on navy."))
        let expected = OnScreenTextStyle(textColor: .white, backgroundColor: .navy, fontSize: 18)
        #expect(await rig.pilot.textStyle == expected)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.events.get().contains(.textStyle(expected)))
    }

    @Test func brainLowContrastRestyleOverridesOptimisticReplyAndKeepsStyle() async {
        let plan = Plan(
            reply: "Changed the text to dark gray on black.",
            steps: [Step(kind: .restyle, text: "dark gray on black")]
        )
        let rig = PilotRig(plans: [plan])
        let outcome = await rig.run("make your replies super subtle dark gray on black")
        guard case .done(let reply?) = outcome else {
            Issue.record("Expected contrast rejection reply, got \(outcome)")
            return
        }
        #expect(reply.contains("too little contrast"))
        #expect(reply.contains("4.5:1"))
        #expect(await rig.pilot.textStyle == OnScreenTextStyle())
        #expect(rig.hands.actions.get().isEmpty)
        #expect(!rig.events.get().contains { if case .textStyle = $0 { return true }; return false })
    }
}
