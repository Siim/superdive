import AppKit
import CoreGraphics
import Foundation
import SuperdiveCore
import SwiftUI
import Testing

@Suite struct AppSubtitleTests {
    static let standardDisplay = CGRect(x: 0, y: 0, width: 1440, height: 900)
    static let narrowDisplay = CGRect(x: 0, y: 0, width: 600, height: 500)

    // MARK: - OverlayModel subtitle lifecycle

    @MainActor
    @Test func listeningPartialsPreserveIDAndReplyReplacesWithNewID() throws {
        let model = OverlayModel()
        #expect(model.isEmpty)
        #expect(model.subtitle == nil)

        model.showSubtitle("  open  ", kind: .listening)
        let first = try #require(model.subtitle)
        #expect(!model.isEmpty)
        #expect(first.text == "open")
        #expect(first.kind == .listening)
        #expect(!first.speaking)
        #expect(first.shown)

        // Streaming partial updates keep the same id so the subtitle banner updates smoothly without flickering.
        model.showSubtitle("open Safari please", kind: .listening)
        let updated = try #require(model.subtitle)
        #expect(updated.id == first.id)
        #expect(updated.text == "open Safari please")
        #expect(updated.kind == .listening)
        #expect(updated.shown)

        // Whitespace-only updates are ignored without blanking the active subtitle.
        model.showSubtitle("   \n\t  ", kind: .listening)
        #expect(model.subtitle?.id == first.id)
        #expect(model.subtitle?.text == "open Safari please")

        // Switching to a reply allocates a new id.
        model.showSubtitle("Opening Safari.", kind: .reply, speaking: true)
        let reply = try #require(model.subtitle)
        #expect(reply.id != first.id)
        #expect(reply.kind == .reply)
        #expect(reply.text == "Opening Safari.")
        #expect(reply.speaking)
        #expect(reply.shown)

        // A subsequent reply also replaces with a fresh id.
        model.showSubtitle("Safari is open.", kind: .reply, speaking: false)
        let secondReply = try #require(model.subtitle)
        #expect(secondReply.id != reply.id)
        #expect(secondReply.text == "Safari is open.")
        #expect(!secondReply.speaking)

        // Status subtitle allocates a new id as well.
        model.showSubtitle("Voice enabled", kind: .status)
        let status = try #require(model.subtitle)
        #expect(status.id != secondReply.id)
        #expect(status.kind == .status)
        #expect(status.text == "Voice enabled")

        // Transient highlight clear() leaves subtitles intact; session-end clearAll() clears them.
        model.clear()
        #expect(model.subtitle == status)
        model.clearAll()
        #expect(model.subtitle == nil)
        #expect(model.isEmpty)
    }

    @MainActor
    @Test func speakingToggleAndPostSpeechAutoHide() async throws {
        let model = OverlayModel()
        model.postSpeechSubtitleAutoHide = .milliseconds(40)

        // setSubtitleSpeaking ignores non-reply subtitles.
        model.showSubtitle("Listening...", kind: .listening)
        model.setSubtitleSpeaking(true)
        #expect(model.subtitle?.speaking == false)

        // Reply begins speaking; while speaking, it stays shown.
        model.showSubtitle("Here is your summary.", kind: .reply, speaking: true)
        #expect(model.subtitle?.speaking == true)
        #expect(model.subtitle?.shown == true)

        // Finishing speech flips `speaking` to false and schedules auto-hide.
        model.setSubtitleSpeaking(false)
        #expect(model.subtitle?.speaking == false)

        let cleared = await Starved.eventually { model.subtitle == nil }
        #expect(cleared, "reply subtitle should fade and clear after speech ends")
        #expect(model.isEmpty)
    }

    @MainActor
    @Test func autoHideFadesAndClearsSubtitle() async throws {
        let model = OverlayModel()
        model.showSubtitle("Connected to T3 Code", kind: .status, autoHide: .milliseconds(35))
        #expect(model.subtitle?.shown == true)
        #expect(!model.isEmpty)

        // Wait for the auto-hide timer to enter fade-out (`shown == false`) or complete clearing.
        let beganFadeOrCleared = await Starved.eventually {
            model.subtitle == nil || model.subtitle?.shown == false
        }
        #expect(beganFadeOrCleared)

        let cleared = await Starved.eventually { model.subtitle == nil }
        #expect(cleared, "autoHide should clear the subtitle after its 120 ms fade")
        #expect(model.isEmpty)
    }

    @MainActor
    @Test func subtitlesDisabledSuppressesAndClearsSubtitles() {
        let model = OverlayModel()
        model.showSubtitle("Visible subtitle", kind: .reply)
        #expect(model.subtitle != nil)
        #expect(!model.isEmpty)

        // Disabling subtitles clears any currently displayed subtitle immediately.
        model.subtitlesEnabled = false
        #expect(model.subtitle == nil)
        #expect(model.isEmpty)

        // New subtitles are suppressed while disabled.
        model.showSubtitle("Should not appear", kind: .listening)
        model.showSubtitle("Also suppressed", kind: .reply, speaking: true)
        #expect(model.subtitle == nil)
        #expect(model.isEmpty)

        // Re-enabling allows subtitles again.
        model.subtitlesEnabled = true
        model.showSubtitle("Back online", kind: .status)
        #expect(model.subtitle?.text == "Back online")
        #expect(!model.isEmpty)
    }

    @MainActor
    @Test func textStyleEventUpdatesOverlayModel() {
        let model = OverlayModel()
        let custom = OnScreenTextStyle(textColor: .yellow, backgroundColor: .black, fontSize: 22)
        model.apply(.textStyle(custom))
        #expect(model.textStyle == custom)
    }

    // MARK: - SubtitleLayout centering & clamping

    @Test func subtitleLayoutCentersAndClampsOnStandardAndNarrowDisplays() {
        // Standard 1440×900 display: horizontally centered, 76 pt above bottom edge.
        let standardFrame = SubtitleLayout.frame(textSize: CGSize(width: 420, height: 54), display: Self.standardDisplay)
        #expect(abs(standardFrame.midX - Self.standardDisplay.midX) < 0.01)
        #expect(abs((Self.standardDisplay.maxY - standardFrame.maxY) - SubtitleLayout.bottomMargin) < 0.01)
        #expect(standardFrame.width == 420)
        #expect(standardFrame.height == 54)
        #expect(Self.standardDisplay.contains(standardFrame))

        // Oversized text width on standard display clamps to 760 pt cap (min(1440 * 0.72, 760) == 760).
        let cappedStandard = SubtitleLayout.frame(textSize: CGSize(width: 1100, height: 64), display: Self.standardDisplay)
        #expect(cappedStandard.width == SubtitleLayout.maxWidthCap)
        #expect(abs(cappedStandard.midX - Self.standardDisplay.midX) < 0.01)
        #expect(Self.standardDisplay.contains(cappedStandard))

        // Narrow 600×500 display: width clamps to 72% (432 pt), horizontally centered with safe margins.
        let narrowFrame = SubtitleLayout.frame(textSize: CGSize(width: 560, height: 58), display: Self.narrowDisplay)
        #expect(abs(narrowFrame.width - 432) < 0.01)
        #expect(abs(narrowFrame.midX - Self.narrowDisplay.midX) < 0.01)
        #expect(narrowFrame.minX >= SubtitleLayout.horizontalMargin)
        #expect(narrowFrame.maxX <= Self.narrowDisplay.maxX - SubtitleLayout.horizontalMargin)
        #expect(abs((Self.narrowDisplay.maxY - narrowFrame.maxY) - SubtitleLayout.bottomMargin) < 0.01)
        #expect(Self.narrowDisplay.contains(narrowFrame))

        // Tiny display: frame stays clamped completely inside display bounds.
        let tinyDisplay = CGRect(x: 0, y: 0, width: 200, height: 120)
        let tinyFrame = SubtitleLayout.frame(textSize: CGSize(width: 300, height: 80), display: tinyDisplay)
        #expect(tinyDisplay.contains(tinyFrame))
        #expect(tinyFrame.width <= tinyDisplay.width)
        #expect(tinyFrame.height <= tinyDisplay.height)
    }

    @Test func subtitleLayoutDisplayRoutingHonorsAnchorAndFallsBackToPrimary() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let screens = [primary, secondary]

        // Nil anchor selects primary display only.
        #expect(SubtitleLayout.showsSubtitle(on: primary, screens: screens, anchor: nil))
        #expect(!SubtitleLayout.showsSubtitle(on: secondary, screens: screens, anchor: nil))

        // Anchor on secondary display routes the subtitle banner to secondary display only.
        let onSecondary = CGPoint(x: 2000, y: 500)
        #expect(!SubtitleLayout.showsSubtitle(on: primary, screens: screens, anchor: onSecondary))
        #expect(SubtitleLayout.showsSubtitle(on: secondary, screens: screens, anchor: onSecondary))

        // Off-screen anchor falls back to primary display.
        let offScreen = CGPoint(x: -500, y: -500)
        #expect(SubtitleLayout.showsSubtitle(on: primary, screens: screens, anchor: offScreen))
        #expect(!SubtitleLayout.showsSubtitle(on: secondary, screens: screens, anchor: offScreen))
    }

    // MARK: - OnScreenTextStyle Estonian colors, subtitle phrases, and subtitleFontSize scaling

    @Test func estonianColorNamesParseCorrectly() {
        let expected: [(String, StyleColor)] = [
            ("must", .black),
            ("valge", .white),
            ("kollane", .yellow),
            ("kuldne", .gold),
            ("oranž", .orange),
            ("oranz", .orange),
            ("punane", .red),
            ("roheline", .green),
            ("sinine", .blue),
            ("tumesinine", .navy),
            ("helesinine", .lightBlue),
            ("lilla", .purple),
            ("roosa", .pink),
            ("hall", .gray),
            ("tumehall", .darkGray),
            ("helehall", .lightGray),
            ("pruun", .brown),
            ("tsüaan", .cyan),
            ("türkiis", .teal),
        ]
        for (name, color) in expected {
            #expect(StyleColor(parsing: name) == color, "Estonian color '\(name)'")
        }
    }

    @Test func subtitleAndEstonianStyleSpecsParseCleanly() throws {
        let cases: [(String, TextStyleChange)] = [
            ("yellow subtitles on black", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black))),
            ("bigger subtitles", TextStyleChange(size: .bigger)),
            ("subtitles size 22", TextStyleChange(size: .points(22))),
            ("suuremad subtiitrid", TextStyleChange(size: .bigger)),
            ("väiksemad subtiitrid", TextStyleChange(size: .smaller)),
            ("kollane mustal", TextStyleChange(textColor: .set(.yellow), backgroundColor: .set(.black))),
            ("valge tumesinisel", TextStyleChange(textColor: .set(.white), backgroundColor: .set(.navy))),
            ("suuremaks", TextStyleChange(size: .bigger)),
            ("väiksemaks", TextStyleChange(size: .smaller)),
            ("taasta stiil", .reset),
        ]
        for (input, expected) in cases {
            let parsed = try #require(TextStyleChange.parse(input), "Failed to parse '\(input)'")
            #expect(parsed == expected, "Mismatch for '\(input)'")
        }

        // Bare subtitle nouns without an actual color or size are rejected.
        #expect(TextStyleChange.parse("subtitles") == nil)
        #expect(TextStyleChange.parse("subtiitrid") == nil)

        // Estonian high-contrast pair applies; low-contrast Estonian pair is still rejected by WCAG AA.
        let validEstonian = try #require(TextStyleChange.parse("valge tumesinisel"))
        let applied = try OnScreenTextStyle().applying(validEstonian).get()
        #expect(applied.textColor == .white)
        #expect(applied.backgroundColor == .navy)
        #expect(applied.meetsContrastRequirement)

        let lowContrastEstonian = try #require(TextStyleChange.parse("kollane valgel"))
        guard case .failure = OnScreenTextStyle().applying(lowContrastEstonian) else {
            Issue.record("Expected WCAG AA rejection for 'kollane valgel' (yellow on white)")
            return
        }
    }

    @Test func subtitleFontSizeScalesSmoothlyFromDefaultAndClamps() throws {
        let defaultStyle = OnScreenTextStyle()
        #expect(defaultStyle.fontSize == nil)
        #expect(defaultStyle.subtitleFontSize == OnScreenTextStyle.defaultSubtitleFontSize)
        #expect(defaultStyle.subtitleFontSize == 20)

        let smaller = try defaultStyle.applying(TextStyleChange(size: .smaller)).get()
        #expect(smaller.subtitleFontSize < defaultStyle.subtitleFontSize)
        #expect(smaller.subtitleFontSize >= OnScreenTextStyle.minSubtitleFontSize)

        let bigger = try defaultStyle.applying(TextStyleChange(size: .bigger)).get()
        #expect(bigger.subtitleFontSize > defaultStyle.subtitleFontSize)

        let size24 = try defaultStyle.applying(TextStyleChange(size: .points(24))).get()
        #expect(size24.subtitleFontSize > bigger.subtitleFontSize)
        #expect(size24.subtitleFontSize <= OnScreenTextStyle.maxSubtitleFontSize)

        let maxed = OnScreenTextStyle(fontSize: OnScreenTextStyle.maxFontSize)
        #expect(maxed.subtitleFontSize == OnScreenTextStyle.maxSubtitleFontSize)
        #expect(maxed.subtitleFontSize == 44)
    }

    // MARK: - SubtitleBannerView Liquid Glass, Custom Style & Increase Contrast Rendering

    @MainActor
    @Test func subtitleBannerRendersDefaultLiquidGlassCustomStyleAndIncreaseContrast() throws {
        let display = CGRect(x: 0, y: 0, width: 600, height: 280)
        let subtitle = OverlayModel.Subtitle(
            id: 1,
            text: "Opening Safari and loading your document.",
            kind: .reply,
            speaking: false,
            shown: true
        )

        let defaultRep = try render(SubtitleBannerView(
            subtitle: subtitle,
            textStyle: OnScreenTextStyle(),
            display: display,
            reduceMotionOverride: true,
            increasedContrastOverride: false
        ))
        let contrastRep = try render(SubtitleBannerView(
            subtitle: subtitle,
            textStyle: OnScreenTextStyle(),
            display: display,
            reduceMotionOverride: true,
            increasedContrastOverride: true
        ))
        let customStyle = OnScreenTextStyle(textColor: .yellow, backgroundColor: .black, fontSize: 22)
        let customRep = try render(SubtitleBannerView(
            subtitle: subtitle,
            textStyle: customStyle,
            display: display,
            reduceMotionOverride: true,
            increasedContrastOverride: false
        ))

        let topBand = CGRect(x: 0, y: 0, width: 600, height: 80)
        let pillBand = CGRect(x: 40, y: 110, width: 520, height: 110)

        // Pill stays anchored above bottomMargin and never paints the top area.
        #expect(opaquePixels(in: defaultRep, rect: topBand) == 0)
        #expect(opaquePixels(in: defaultRep, rect: pillBand) > 500)
        #expect(opaquePixels(in: contrastRep, rect: pillBand) > 500)
        #expect(opaquePixels(in: customRep, rect: pillBand) > 500)

        // Default Liquid Glass pill is translucent (~80% fill), while Increase Contrast and custom solid styles fill opaquely.
        let defaultSolid = opaquePixels(in: defaultRep, rect: pillBand, threshold: 245)
        let contrastSolid = opaquePixels(in: contrastRep, rect: pillBand, threshold: 245)
        let customSolid = opaquePixels(in: customRep, rect: pillBand, threshold: 245)
        #expect(contrastSolid > defaultSolid, "Increase Contrast should use an opaque pill fill (\(contrastSolid) vs \(defaultSolid))")
        #expect(customSolid > defaultSolid, "Custom WCAG AA background should use an opaque solid fill (\(customSolid) vs \(defaultSolid))")
    }

    @MainActor
    private func render<V: View>(_ view: V) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        var cgImage: CGImage?
        renderer.render { size, draw in
            let width = max(1, Int(size.width.rounded(.up)))
            let height = max(1, Int(size.height.rounded(.up)))
            guard let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            context.clear(CGRect(origin: .zero, size: CGSize(width: width, height: height)))
            draw(context)
            cgImage = context.makeImage()
        }
        return NSBitmapImageRep(cgImage: try #require(cgImage, "ImageRenderer produced no image"))
    }

    private func opaquePixels(in rep: NSBitmapImageRep, rect: CGRect, threshold: UInt8 = 0) -> Int {
        let minX = max(0, Int(rect.minX.rounded(.down)))
        let maxX = min(rep.pixelsWide, Int(rect.maxX.rounded(.up)))
        let minY = max(0, Int(rect.minY.rounded(.down)))
        let maxY = min(rep.pixelsHigh, Int(rect.maxY.rounded(.up)))
        guard minX < maxX, minY < maxY else { return 0 }
        var count = 0
        for y in minY..<maxY {
            for x in minX..<maxX {
                let alpha = UInt8(((rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) * 255).rounded())
                if alpha > threshold { count += 1 }
            }
        }
        return count
    }
}
