import AppKit
import CoreGraphics
import Foundation
import Observation
import SwiftUI
import Testing
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import enum SuperdiveCore.ConfirmMode
import enum SuperdiveCore.DrawingGeometry
import enum SuperdiveCore.DrawingShape
import enum SuperdiveCore.Outcome
import struct SuperdiveCore.OverlayDrawing
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.PilotState
import struct SuperdiveCore.Plan
import struct SuperdiveCore.Step
import enum SuperdiveCore.StepKind
import struct SuperdiveCore.Timing
import struct SuperdiveCore.Usage
import enum SuperdiveCore.VoiceMode

/// Deterministic 2× Retina (2560×1520 px) product screenshot gallery rendered directly from Superdive's
/// live SwiftUI HUD, Overlay, Subtitle, and AgentPointerArt views over clean staged macOS 26 backdrops.
///
/// Gated behind `SUPERDIVE_SCREENSHOTS=1` so normal `swift test` skips immediately without touching disk.
/// Run with: `SUPERDIVE_SCREENSHOTS=1 swift test --filter ScreenshotGalleryLiveTests`.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_SCREENSHOTS"] == "1"))
struct ScreenshotGalleryLiveTests {
    private static let canvasSize = CGSize(width: 1280, height: 760)
    private static let canvasRect = CGRect(origin: .zero, size: canvasSize)
    private static let retinaScale: CGFloat = 2.0
    private static let expectedPixelWidth = Int(canvasSize.width * retinaScale)
    private static let expectedPixelHeight = Int(canvasSize.height * retinaScale)

    /// Walks up 3 path components from `Tests/SuperdiveMacTests/ScreenshotGalleryLiveTests.swift` to repo root.
    private static var outputDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("assets/screenshots", isDirectory: true)
    }

    @Test func generateRetinaScreenshotGallery() async throws {
        _ = NSApplication.shared

        let directory = Self.outputDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        try renderHeroInAction(to: directory.appendingPathComponent("hero-in-action.png"))
        try renderArrowAndHUD(to: directory.appendingPathComponent("arrow-and-hud.png"))
        try renderOverlaysInAction(to: directory.appendingPathComponent("overlays-in-action.png"))
        try await renderReviewCard(to: directory.appendingPathComponent("review-card.png"))
        try renderVoiceAnswerSubtitles(to: directory.appendingPathComponent("voice-answer-subtitles.png"))
    }

    // MARK: - 1. hero-in-action.png

    private func renderHeroInAction(to url: URL) throws {
        let (settings, cleanup) = makeEphemeralSettings()
        defer { cleanup() }
        settings.app.voiceMode = .openMic
        settings.app.voiceReply.enabled = true

        let session = ScreenshotSession()
        session.micStaysOpen = true
        session.micLive = true
        session.request = "Reply to Sarah about Friday's launch"
        session.hasTask = true
        session.tasksStarted = 1

        let hud = HUDModel(session: session, settings: settings)
        hud.autoHides = false
        hud.expandsPlanByDefault = true
        defer { hud.dismiss() }

        let steps = [
            Step(kind: .openApp, app: "Mail"),
            Step(kind: .click, target: "Compose"),
            Step(kind: .say, text: "Draft Friday launch update"),
        ]
        hud.apply(.state(.routing))
        hud.apply(.plan(Plan(steps: steps)))
        hud.apply(.step(index: 0, steps[0]))
        hud.apply(.state(.acting))
        hud.apply(.stepFinished(index: 0))
        hud.apply(.step(index: 1, steps[1]))
        hud.planExpanded = true

        #expect(hud.phase == .acting)
        #expect(hud.card == .plan)

        let overlay = OverlayModel()
        overlay.apply(.target(StagedMailInboxWindow.composeButtonRect, label: "Compose"))
        overlay.showSubtitle("Opening a reply to Sarah now.", kind: .reply, speaking: true)
        defer { overlay.clearAll() }

        let pointerPose = AgentPointerArt.Pose(
            tilt: -0.17,
            press: 0.0,
            presence: 1.0,
            ripple: nil,
            travel: CGVector(dx: -0.82, dy: -0.57),
            streak: 0.72,
            glow: 1.0
        )
        let pointerTipTarget = CGPoint(
            x: StagedMailInboxWindow.composeButtonRect.maxX - 18,
            y: StagedMailInboxWindow.composeButtonRect.maxY - 2
        )

        let scene = ZStack(alignment: .topLeading) {
            StagedDesktopBackdrop(activeApp: "Mail", variant: .sapphireDusk, sensing: true)
            StagedMailInboxWindow()
            OverlayView(
                model: overlay,
                screen: Self.canvasRect,
                screens: [Self.canvasRect],
                reduceMotionOverride: true,
                increasedContrastOverride: false
            )
            FrostedHUDPanel(model: hud)
                .offset(x: 816, y: 42)
            AgentPointerSprite(
                style: .glass,
                pose: pointerPose,
                tipAt: pointerTipTarget,
                canvasSize: CGSize(width: 160, height: 160),
                localTip: CGPoint(x: 72, y: 68)
            )
        }

        try renderRetinaPNG(scene, to: url)
    }

    // MARK: - 2. arrow-and-hud.png

    private func renderArrowAndHUD(to url: URL) throws {
        let (listeningSettings, cleanupListening) = makeEphemeralSettings()
        defer { cleanupListening() }
        listeningSettings.app.voiceMode = .openMic
        listeningSettings.app.voiceReply.enabled = true

        let listeningSession = ScreenshotSession()
        listeningSession.micStaysOpen = true
        listeningSession.micLive = true
        listeningSession.micStreaming = true
        listeningSession.micLevel = 0.84
        listeningSession.partialTranscript = "Click Send Launch Recap"

        let listeningHUD = HUDModel(session: listeningSession, settings: listeningSettings)
        listeningHUD.autoHides = false
        listeningHUD.openSession()
        defer { listeningHUD.dismiss() }

        #expect(listeningHUD.phase == .listening)
        #expect(listeningHUD.card == nil)

        let (orbSettings, cleanupOrb) = makeEphemeralSettings()
        defer { cleanupOrb() }
        let orbSession = ScreenshotSession()
        orbSession.hasTask = true
        orbSession.tasksStarted = 1

        let orbHUD = HUDModel(session: orbSession, settings: orbSettings)
        orbHUD.autoHides = false
        orbHUD.openSession(minimized: true)
        orbHUD.apply(.state(.routing))
        orbHUD.apply(.state(.acting))
        defer { orbHUD.dismiss() }

        #expect(orbHUD.showsOrb)
        #expect(orbHUD.orbState == .acting)

        let overlay = OverlayModel()
        overlay.apply(.target(StagedReleaseStudioWindow.targetButtonRect, label: "Send Launch Recap"))
        defer { overlay.clearAll() }

        let pressPose = AgentPointerArt.Pose(
            tilt: 0.14,
            press: 0.45,
            presence: 1.0,
            ripple: 0.55,
            travel: CGVector(dx: 0.72, dy: -0.69),
            streak: 0.54,
            glow: 1.0
        )
        let pressTipTarget = CGPoint(
            x: StagedReleaseStudioWindow.targetButtonRect.midX - 8,
            y: StagedReleaseStudioWindow.targetButtonRect.midY + 2
        )

        let scene = ZStack(alignment: .topLeading) {
            StagedDesktopBackdrop(activeApp: "Release Studio", variant: .midnightTeal, sensing: true)
            StagedReleaseStudioWindow()
            OverlayView(
                model: overlay,
                screen: Self.canvasRect,
                screens: [Self.canvasRect],
                reduceMotionOverride: true,
                increasedContrastOverride: false
            )
            // Compact Liquid Glass Listening pill in top-left with real frosted backdrop.
            FrostedHUDPanel(model: listeningHUD)
                .offset(x: 64, y: 60)
            // Bare minimized SessionOrb floating directly over wallpaper (zero circular disc / backdrop).
            HUDRootView(model: orbHUD) { _ in }
                .offset(x: 1148, y: 60)
            // Bare glowing Superdive arrow landing mid-press with luminous cyan-white ripple & aura.
            AgentPointerSprite(
                style: .glass,
                pose: pressPose,
                tipAt: pressTipTarget,
                canvasSize: CGSize(width: 180, height: 180),
                localTip: CGPoint(x: 82, y: 78)
            )
        }

        try renderRetinaPNG(scene, to: url)
    }

    // MARK: - 3. overlays-in-action.png

    private func renderOverlaysInAction(to url: URL) throws {
        let overlay = OverlayModel()
        defer { overlay.clearAll() }

        // Step 1: Numbered amber teach box around "Export Project" with corner brackets and frosted pill.
        overlay.apply(.drawing(OverlayDrawing(
            shape: .box,
            geometry: .rect(StagedMotionExportWindow.exportProjectRect),
            label: "Open export sheet",
            stepNumber: 1
        )))

        // Step 2: Numbered amber arrow connecting "Format: ProRes" to "4K 60fps" with micro-reticles & pill.
        overlay.apply(.drawing(OverlayDrawing(
            shape: .arrow,
            geometry: .arrow(
                from: StagedMotionExportWindow.formatProResRect,
                to: StagedMotionExportWindow.preset4KRect
            ),
            label: "Switch preset",
            stepNumber: 2
        )))

        // Step 3: Luminous amber PointAnnotation target ring on "Render" with frosted label pill.
        overlay.apply(.annotation(StagedMotionExportWindow.renderButtonRect, label: "Start render"))

        // Bottom-center Liquid Glass subtitle guidance.
        overlay.showSubtitle(
            "Pick ProRes 4K here, then click Render when you're ready.",
            kind: .reply,
            speaking: false
        )

        #expect(overlay.drawings.count == 2)
        #expect(overlay.annotation?.shown == true)
        #expect(overlay.subtitle?.shown == true)

        let scene = ZStack(alignment: .topLeading) {
            StagedDesktopBackdrop(activeApp: "Motion Studio", variant: .obsidianViolet, sensing: true)
            StagedMotionExportWindow()
            OverlayView(
                model: overlay,
                screen: Self.canvasRect,
                screens: [Self.canvasRect],
                reduceMotionOverride: true,
                increasedContrastOverride: false
            )
        }

        try renderRetinaPNG(scene, to: url)
    }

    // MARK: - 4. review-card.png

    private func renderReviewCard(to url: URL) async throws {
        let (settings, cleanup) = makeEphemeralSettings()
        defer { cleanup() }
        settings.app.voiceMode = .openMic

        let session = ScreenshotSession()
        session.confirmMode = .countdown(.milliseconds(5000))
        session.reviewPlace = ReviewPlace(
            app: "Mail",
            window: "Friday launch recap & metrics",
            recipient: "sarah@acme.dev"
        )
        session.hasTask = true
        session.tasksStarted = 1

        let toStep = Step(kind: .type, target: "the To field", text: "sarah@acme.dev")
        let subjectStep = Step(kind: .type, target: "the Subject field", text: "Friday launch recap & metrics")
        let bodyStep = Step(
            kind: .type,
            target: "the message body",
            text: "Hi Sarah — everything is green for Friday's launch. Deck and rollout checklist are attached."
        )
        let sendStep = Step(kind: .click, target: "the Send button", risky: true)
        let plan = Plan(steps: [toStep, subjectStep, bodyStep, sendStep])

        let hud = HUDModel(session: session, settings: settings)
        hud.autoHides = false
        defer { hud.dismiss() }

        hud.apply(.state(.routing))
        hud.apply(.plan(plan))
        hud.apply(.step(index: 0, toStep))
        hud.apply(.state(.acting))
        hud.apply(.stepFinished(index: 0))
        hud.apply(.stepFinished(index: 1))
        hud.apply(.stepFinished(index: 2))
        hud.apply(.step(index: 3, sendStep))
        hud.apply(.confirm(sendStep))
        hud.apply(.state(.confirming))

        #expect(hud.phase == .needsYou)
        #expect(hud.card == .review)
        #expect(hud.countdown != nil)

        // Advance ~1.6 s into the 5.0 s countdown so CountdownBar renders genuinely near ~68% remaining.
        try await Task.sleep(for: .milliseconds(1600))

        let overlay = OverlayModel()
        overlay.apply(.target(StagedMailComposeWindow.sendButtonRect, label: "Send"))
        defer { overlay.clearAll() }

        let poisedPose = AgentPointerArt.Pose(
            tilt: -0.06,
            press: 0.0,
            presence: 1.0,
            ripple: nil,
            travel: CGVector(dx: -0.60, dy: -0.80),
            streak: 0.0,
            glow: 0.80
        )
        let poisedTip = CGPoint(
            x: StagedMailComposeWindow.sendButtonRect.maxX - 10,
            y: StagedMailComposeWindow.sendButtonRect.maxY - 4
        )

        let scene = ZStack(alignment: .topLeading) {
            StagedDesktopBackdrop(activeApp: "Mail", variant: .sapphireDusk, sensing: true)
            StagedMailComposeWindow()
            OverlayView(
                model: overlay,
                screen: Self.canvasRect,
                screens: [Self.canvasRect],
                reduceMotionOverride: true,
                increasedContrastOverride: false
            )
            AgentPointerSprite(
                style: .glass,
                pose: poisedPose,
                tipAt: poisedTip,
                canvasSize: CGSize(width: 140, height: 140),
                localTip: CGPoint(x: 64, y: 60)
            )
            FrostedHUDPanel(model: hud)
                .offset(x: 816, y: 102)
        }

        try renderRetinaPNG(scene, to: url)
    }

    // MARK: - 5. voice-answer-subtitles.png

    private func renderVoiceAnswerSubtitles(to url: URL) throws {
        let (settings, cleanup) = makeEphemeralSettings()
        defer { cleanup() }
        settings.app.voiceMode = .openMic
        settings.app.voiceReply.enabled = true

        let replyText = "Your 3:00 PM design review moved to Studio B — I updated the calendar invite."
        let session = ScreenshotSession()
        session.request = "Move my 3 PM design review to Studio B"
        session.isSpeakingReply = true
        session.scribeSeconds = 2.4

        let hud = HUDModel(session: session, settings: settings)
        hud.autoHides = false
        hud.voiceRepliesEnabled = true
        hud.isSpeakingReply = true
        defer { hud.dismiss() }

        hud.apply(.state(.routing))
        hud.apply(.state(.acting))
        hud.apply(.timing(Timing(.brain, firstStep: .milliseconds(380), turn: .milliseconds(860))))
        hud.apply(.usage(Usage(input: 1180, output: 44)))
        hud.apply(.reply(replyText))
        hud.apply(.outcome(.done(replyText)))
        hud.apply(.state(.done))

        #expect(hud.phase == .done)
        #expect(hud.card == .answer)
        #expect(hud.isSpeakingReply)

        let overlay = OverlayModel()
        overlay.showSubtitle(replyText, kind: .reply, speaking: true)
        defer { overlay.clearAll() }

        let scene = ZStack(alignment: .topLeading) {
            StagedDesktopBackdrop(activeApp: "Calendar", variant: .auroraSlate, sensing: true)
            StagedCalendarWindow()
            FrostedHUDPanel(model: hud)
                .offset(x: 822, y: 52)
            OverlayView(
                model: overlay,
                screen: Self.canvasRect,
                screens: [Self.canvasRect],
                reduceMotionOverride: true,
                increasedContrastOverride: false
            )
        }

        try renderRetinaPNG(scene, to: url)
    }

    // MARK: - PNG Export & Settings Helpers

    private func makeEphemeralSettings() -> (SettingsStore, () -> Void) {
        let suiteName = "superdive.tests.screenshots.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = SettingsStore(defaults: defaults)
        return (store, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func renderRetinaPNG<V: View>(_ view: V, to url: URL) throws {
        let content = view
            .frame(width: Self.canvasSize.width, height: Self.canvasSize.height, alignment: .topLeading)
            .clipped()
            .environment(\.colorScheme, .dark)

        // Host in an offscreen AppKit NSWindow + NSHostingView so SwiftUI ScrollViews (PlanCard steps,
        // ReviewCard detail trays, AnswerCard bodies), NSTextField CommandField, and material backdrops render cleanly.
        let hostingView = NSHostingView(rootView: content)
        hostingView.frame = NSRect(origin: .zero, size: Self.canvasSize)
        hostingView.appearance = NSAppearance(named: .darkAqua)
        hostingView.wantsLayer = true

        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -16_000, y: -16_000), size: Self.canvasSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .clear
        window.isOpaque = true
        window.contentView = hostingView
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()
        CATransaction.flush()

        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Self.expectedPixelWidth,
                pixelsHigh: Self.expectedPixelHeight,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ),
            "Failed to allocate 2x Retina bitmap for \(url.lastPathComponent)"
        )
        bitmap.size = NSSize(width: Self.canvasSize.width, height: Self.canvasSize.height)
        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)

        let pngData = try #require(
            bitmap.representation(using: .png, properties: [:]),
            "Failed to encode PNG for \(url.lastPathComponent)"
        )
        try pngData.write(to: url, options: .atomic)

        let savedData = try Data(contentsOf: url)
        #expect(!savedData.isEmpty, "\(url.lastPathComponent) must be non-empty")
        let verified = try #require(
            NSBitmapImageRep(data: savedData),
            "\(url.lastPathComponent) must decode as a valid PNG"
        )
        #expect(verified.pixelsWide == Self.expectedPixelWidth)
        #expect(verified.pixelsHigh == Self.expectedPixelHeight)
    }
}

// MARK: - Test Session Stand-In

@MainActor
@Observable
private final class ScreenshotSession: SessionController {
    @ObservationIgnored let events: AsyncStream<PilotEvent> = AsyncStream { _ in }
    var request: String?
    var confirmMode: ConfirmMode = .explicit
    var micLevel: Double = 0
    var partialTranscript = ""
    var micLive = false
    var micStaysOpen = false
    var micStreaming = false
    var screenObserved = false
    var computerAudioOn = false
    var scribeSeconds: Double = 0
    var isSpeakingReply = false
    var hasTask = false
    var tasksStarted = 0
    var checkingSentences = false
    var reviewPlace: ReviewPlace?
    var foregroundRequest: ForegroundRequest?
    var frontApp: String?
    var notice: String?
    @ObservationIgnored var onDraftReturned: ((String) -> Void)?
    @ObservationIgnored var onStop: (() -> Void)?

    func submit(_ request: String) {}
    func startListening() { micLive = true }
    func stopListening() { micLive = false }
    func pause() {}
    func stop() {}
    func resume() {}
    func answerConfirm(_ approved: Bool) {}
}

// MARK: - Real HUD & AgentPointer Wrappers

/// Wraps Superdive's real `SessionPanel` with a subtle frosted dark material backing + ambient shadow
/// matching `HUDController`'s `NSVisualEffectView(material: .hudWindow)` so Liquid Glass surfaces read crisply.
private struct FrostedHUDPanel: View {
    let model: HUDModel

    var body: some View {
        let radius = model.isRounded ? HUDMetrics.stripRadius : HUDMetrics.cardRadius
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        SessionPanel(model: model)
            .background(
                ZStack {
                    shape.fill(Color(.sRGB, red: 0.055, green: 0.07, blue: 0.10, opacity: 0.50))
                    shape.fill(.ultraThinMaterial)
                }
            )
            .clipShape(shape)
            .shadow(color: Color.black.opacity(0.46), radius: 24, x: 0, y: 14)
            .shadow(color: Color.black.opacity(0.28), radius: 6, x: 0, y: 2)
            .environment(\.colorScheme, .dark)
    }
}

/// Renders Superdive's real `AgentPointerArt.image(...)` at 2× Retina and places its tip at `tipAt`.
private struct AgentPointerSprite: View {
    let style: AgentPointerStyle
    let pose: AgentPointerArt.Pose
    let tipAt: CGPoint
    var canvasSize: CGSize = CGSize(width: 160, height: 160)
    var localTip: CGPoint = CGPoint(x: 72, y: 68)

    var body: some View {
        if let cgImage = AgentPointerArt.image(
            style: style,
            size: canvasSize,
            tip: localTip,
            pose: pose,
            scale: 2.0,
            increasedContrast: false
        ) {
            Image(decorative: cgImage, scale: 2.0, orientation: .up)
                .frame(width: canvasSize.width, height: canvasSize.height)
                .offset(x: tipAt.x - localTip.x, y: tipAt.y - localTip.y)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Staged macOS 26 Desktop Backdrop

private enum WallpaperVariant {
    case sapphireDusk
    case midnightTeal
    case obsidianViolet
    case auroraSlate
}

private struct StagedDesktopBackdrop: View {
    let activeApp: String
    let variant: WallpaperVariant
    var sensing: Bool = true

    var body: some View {
        ZStack(alignment: .topLeading) {
            wallpaperLayers
            StagedMenuBar(activeApp: activeApp, sensing: sensing)
            VStack {
                Spacer()
                StagedDock()
                    .padding(.bottom, 8)
            }
            .frame(width: 1280, height: 760)
        }
        .frame(width: 1280, height: 760)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private var wallpaperLayers: some View {
        ZStack {
            LinearGradient(
                colors: baseGradientColors,
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [primaryBloomColor.opacity(0.56), primaryBloomColor.opacity(0.18), .clear],
                center: UnitPoint(x: 0.18, y: 0.18),
                startRadius: 20,
                endRadius: 540
            )

            RadialGradient(
                colors: [secondaryBloomColor.opacity(0.48), secondaryBloomColor.opacity(0.14), .clear],
                center: UnitPoint(x: 0.84, y: 0.32),
                startRadius: 20,
                endRadius: 520
            )

            RadialGradient(
                colors: [accentBloomColor.opacity(0.42), accentBloomColor.opacity(0.10), .clear],
                center: UnitPoint(x: 0.62, y: 0.90),
                startRadius: 10,
                endRadius: 460
            )

            // Subtle architectural glass light ribbons reminiscent of macOS Tahoe wallpapers.
            Ellipse()
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.08), Color.cyan.opacity(0.05), .clear],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.5
                )
                .frame(width: 1480, height: 620)
                .rotationEffect(.degrees(-14))
                .offset(x: -40, y: 80)

            Ellipse()
                .stroke(
                    LinearGradient(
                        colors: [.clear, Color(.sRGB, red: 0.45, green: 0.78, blue: 1.0, opacity: 0.07), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    lineWidth: 1
                )
                .frame(width: 1240, height: 500)
                .rotationEffect(.degrees(9))
                .offset(x: 110, y: -90)
        }
        .frame(width: 1280, height: 760)
    }

    private var baseGradientColors: [Color] {
        switch variant {
        case .sapphireDusk:
            [
                Color(.sRGB, red: 0.04, green: 0.07, blue: 0.13),
                Color(.sRGB, red: 0.06, green: 0.11, blue: 0.19),
                Color(.sRGB, red: 0.05, green: 0.08, blue: 0.14),
            ]
        case .midnightTeal:
            [
                Color(.sRGB, red: 0.035, green: 0.075, blue: 0.12),
                Color(.sRGB, red: 0.05, green: 0.13, blue: 0.18),
                Color(.sRGB, red: 0.06, green: 0.08, blue: 0.15),
            ]
        case .obsidianViolet:
            [
                Color(.sRGB, red: 0.05, green: 0.06, blue: 0.12),
                Color(.sRGB, red: 0.08, green: 0.09, blue: 0.18),
                Color(.sRGB, red: 0.05, green: 0.07, blue: 0.13),
            ]
        case .auroraSlate:
            [
                Color(.sRGB, red: 0.04, green: 0.08, blue: 0.13),
                Color(.sRGB, red: 0.06, green: 0.12, blue: 0.19),
                Color(.sRGB, red: 0.07, green: 0.09, blue: 0.16),
            ]
        }
    }

    private var primaryBloomColor: Color {
        switch variant {
        case .sapphireDusk: Color(.sRGB, red: 0.12, green: 0.34, blue: 0.64)
        case .midnightTeal: Color(.sRGB, red: 0.09, green: 0.42, blue: 0.56)
        case .obsidianViolet: Color(.sRGB, red: 0.25, green: 0.20, blue: 0.54)
        case .auroraSlate: Color(.sRGB, red: 0.11, green: 0.38, blue: 0.54)
        }
    }

    private var secondaryBloomColor: Color {
        switch variant {
        case .sapphireDusk: Color(.sRGB, red: 0.08, green: 0.44, blue: 0.52)
        case .midnightTeal: Color(.sRGB, red: 0.14, green: 0.36, blue: 0.72)
        case .obsidianViolet: Color(.sRGB, red: 0.12, green: 0.38, blue: 0.58)
        case .auroraSlate: Color(.sRGB, red: 0.20, green: 0.32, blue: 0.66)
        }
    }

    private var accentBloomColor: Color {
        switch variant {
        case .sapphireDusk: Color(.sRGB, red: 0.28, green: 0.19, blue: 0.44)
        case .midnightTeal: Color(.sRGB, red: 0.16, green: 0.34, blue: 0.46)
        case .obsidianViolet: Color(.sRGB, red: 0.40, green: 0.21, blue: 0.36)
        case .auroraSlate: Color(.sRGB, red: 0.14, green: 0.42, blue: 0.46)
        }
    }
}

private struct StagedMenuBar: View {
    let activeApp: String
    let sensing: Bool

    var body: some View {
        HStack(spacing: 16) {
            HStack(spacing: 15) {
                Image(systemName: "apple.logo")
                    .font(.system(size: 13, weight: .semibold))
                Text(activeApp)
                    .font(.system(size: 12.5, weight: .semibold))
                Group {
                    Text("File")
                    Text("Edit")
                    Text("View")
                    Text("Window")
                    Text("Help")
                }
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(Color.white.opacity(0.82))
            }

            Spacer()

            HStack(spacing: 13) {
                // Superdive's Facet menu bar mark with subtle active indicator dot.
                ZStack(alignment: .topTrailing) {
                    FacetGlyph(seam: 0.85)
                        .fill(Color.white.opacity(0.95))
                        .frame(width: 11, height: 14)
                    if sensing {
                        Circle()
                            .fill(HUDColor.luminousSky)
                            .frame(width: 4.5, height: 4.5)
                            .offset(x: 3.5, y: -1)
                    }
                }
                Image(systemName: "wifi")
                    .font(.system(size: 11.5, weight: .medium))
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                Image(systemName: "switch.2")
                    .font(.system(size: 11.5, weight: .medium))
                Text("Thu 14:22")
                    .font(.system(size: 12.5, weight: .medium))
                    .monospacedDigit()
            }
            .foregroundStyle(Color.white.opacity(0.90))
        }
        .foregroundStyle(Color.white)
        .padding(.horizontal, 16)
        .frame(width: 1280, height: 28)
        .background(Color.black.opacity(0.32))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.75)
        }
    }
}

private struct StagedDock: View {
    private struct DockApp: Identifiable {
        let id: Int
        let icon: String
        let top: Color
        let bottom: Color
        let active: Bool
    }

    private let apps: [DockApp] = [
        DockApp(id: 0, icon: "folder.fill", top: Color(.sRGB, red: 0.25, green: 0.62, blue: 0.98), bottom: Color(.sRGB, red: 0.14, green: 0.42, blue: 0.86), active: true),
        DockApp(id: 1, icon: "safari.fill", top: Color(.sRGB, red: 0.22, green: 0.72, blue: 0.98), bottom: Color(.sRGB, red: 0.12, green: 0.46, blue: 0.90), active: true),
        DockApp(id: 2, icon: "envelope.fill", top: Color(.sRGB, red: 0.26, green: 0.58, blue: 0.96), bottom: Color(.sRGB, red: 0.16, green: 0.36, blue: 0.84), active: true),
        DockApp(id: 3, icon: "calendar", top: Color(.sRGB, red: 0.90, green: 0.32, blue: 0.34), bottom: Color(.sRGB, red: 0.68, green: 0.18, blue: 0.22), active: false),
        DockApp(id: 4, icon: "note.text", top: Color(.sRGB, red: 0.96, green: 0.78, blue: 0.26), bottom: Color(.sRGB, red: 0.84, green: 0.58, blue: 0.14), active: false),
        DockApp(id: 5, icon: "terminal.fill", top: Color(.sRGB, red: 0.22, green: 0.25, blue: 0.30), bottom: Color(.sRGB, red: 0.10, green: 0.12, blue: 0.16), active: true),
    ]

    var body: some View {
        HStack(spacing: 10) {
            ForEach(apps) { app in
                VStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .fill(LinearGradient(colors: [app.top, app.bottom], startPoint: .top, endPoint: .bottom))
                        .frame(width: 30, height: 30)
                        .overlay(
                            Image(systemName: app.icon)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color.white.opacity(0.94))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
                        )
                    Circle()
                        .fill(Color.white.opacity(app.active ? 0.72 : 0))
                        .frame(width: 3, height: 3)
                }
            }

            Rectangle()
                .fill(Color.white.opacity(0.18))
                .frame(width: 1, height: 26)
                .padding(.horizontal, 2)

            // Superdive app tile
            VStack(spacing: 3) {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(LinearGradient(
                        colors: [Color(.sRGB, red: 0.16, green: 0.18, blue: 0.23), Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12)],
                        startPoint: .top,
                        endPoint: .bottom
                    ))
                    .frame(width: 30, height: 30)
                    .overlay(
                        FacetGlyph(seam: 0.9)
                            .fill(Color.white)
                            .frame(width: 13, height: 16)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.26), lineWidth: 0.75)
                    )
                Circle()
                    .fill(HUDColor.luminousSky)
                    .frame(width: 3.5, height: 3.5)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.sRGB, red: 0.08, green: 0.10, blue: 0.14, opacity: 0.62))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.36), radius: 14, y: 6)
    }
}

// MARK: - Reusable macOS Window Chrome

private struct TrafficLights: View {
    var body: some View {
        HStack(spacing: 7.5) {
            Circle().fill(Color(.sRGB, red: 1.0, green: 0.37, blue: 0.34)).frame(width: 11.5, height: 11.5)
            Circle().fill(Color(.sRGB, red: 1.0, green: 0.74, blue: 0.18)).frame(width: 11.5, height: 11.5)
            Circle().fill(Color(.sRGB, red: 0.16, green: 0.78, blue: 0.25)).frame(width: 11.5, height: 11.5)
        }
    }
}

private struct StagedWindowShell<Content: View>: View {
    let frame: CGRect
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        content()
            .frame(width: frame.width, height: frame.height, alignment: .topLeading)
            .background(Color(.sRGB, red: 0.095, green: 0.108, blue: 0.138, opacity: 0.94))
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.22), Color.white.opacity(0.08)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
            )
            .shadow(color: Color.black.opacity(0.50), radius: 34, x: 0, y: 18)
            .offset(x: frame.minX, y: frame.minY)
            .environment(\.colorScheme, .dark)
    }
}

private struct ToolbarChipButton: View {
    let title: String
    var icon: String? = nil
    var prominent: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .semibold))
            }
            Text(title)
                .font(.system(size: 12.5, weight: prominent ? .semibold : .medium))
                .lineLimit(1)
        }
        .foregroundStyle(prominent ? Color.white : Color.white.opacity(0.90))
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(
                    prominent
                        ? LinearGradient(
                            colors: [Color(.sRGB, red: 0.21, green: 0.56, blue: 0.98), Color(.sRGB, red: 0.15, green: 0.43, blue: 0.88)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        : LinearGradient(
                            colors: [Color.white.opacity(0.11), Color.white.opacity(0.07)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(prominent ? 0.28 : 0.14), lineWidth: 0.75)
        )
    }
}

// MARK: - Scene 1 Window: Staged Mail Inbox

private struct StagedMailInboxWindow: View {
    static let windowFrame = CGRect(x: 72, y: 66, width: 1136, height: 616)
    static let sidebarWidth: CGFloat = 204
    static let toolbarHeight: CGFloat = 52
    static let composeButtonRect = CGRect(
        x: windowFrame.minX + sidebarWidth + 1 + 24,
        y: windowFrame.minY + 12,
        width: 108,
        height: 28
    )

    private struct ThreadItem: Identifiable {
        let id: Int
        let sender: String
        let time: String
        let subject: String
        let snippet: String
        let unread: Bool
        let selected: Bool
    }

    private let threads: [ThreadItem] = [
        ThreadItem(id: 0, sender: "Sarah Chen", time: "14:15", subject: "Friday launch checklist?",
                   snippet: "Are we still on track for Friday's 10 AM release? Can you send the recap…", unread: true, selected: true),
        ThreadItem(id: 1, sender: "Marcus Vance", time: "13:40", subject: "Q4 telemetry & latency numbers",
                   snippet: "P95 dropped another 18% after the local vision prewarm landed yesterday.", unread: true, selected: false),
        ThreadItem(id: 2, sender: "Elena Rostova", time: "12:08", subject: "Liquid Glass HUD polish",
                   snippet: "Shared the final rim highlights and icon seam specs in Figma.", unread: false, selected: false),
        ThreadItem(id: 3, sender: "Release Bot", time: "11:22", subject: "Superdive 2.4.0-rc2 signed",
                   snippet: "Notarization succeeded and universal DMG checksums are verified.", unread: false, selected: false),
        ThreadItem(id: 4, sender: "David Kim", time: "Yesterday", subject: "Studio B booking confirmed",
                   snippet: "Moved our Thursday afternoon review room to Studio B on the 4th floor.", unread: false, selected: false),
    ]

    var body: some View {
        StagedWindowShell(frame: Self.windowFrame) {
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    sidebar
                    Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1)
                    VStack(spacing: 0) {
                        toolbarBackground
                        Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
                        HStack(spacing: 0) {
                            messageList
                            Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1)
                            messageDetail
                        }
                    }
                }

                // Exact-coordinate Compose button aligned to `composeButtonRect`.
                ToolbarChipButton(title: "Compose", icon: "square.and.pencil", prominent: true)
                    .frame(width: Self.composeButtonRect.width, height: Self.composeButtonRect.height)
                    .offset(
                        x: Self.composeButtonRect.minX - Self.windowFrame.minX,
                        y: Self.composeButtonRect.minY - Self.windowFrame.minY
                    )
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 18) {
            TrafficLights()
                .padding(.top, 18)
                .padding(.leading, 18)

            VStack(alignment: .leading, spacing: 4) {
                Text("MAILBOXES")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.42))
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)

                mailboxRow(icon: "tray.fill", title: "Inbox", count: "4", selected: true)
                mailboxRow(icon: "star", title: "VIP", count: nil, selected: false)
                mailboxRow(icon: "paperplane", title: "Sent", count: nil, selected: false)
                mailboxRow(icon: "doc.text", title: "Drafts", count: "2", selected: false)
                mailboxRow(icon: "archivebox", title: "Archive", count: nil, selected: false)
                mailboxRow(icon: "flag", title: "Flagged", count: "1", selected: false)
            }
            .padding(.horizontal, 10)

            Spacer()
        }
        .frame(width: Self.sidebarWidth)
        .background(Color(.sRGB, red: 0.115, green: 0.130, blue: 0.168, opacity: 0.96))
    }

    private func mailboxRow(icon: String, title: String, count: String?, selected: Bool) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(selected ? HUDColor.luminousSky : Color.white.opacity(0.66))
                .frame(width: 16)
            Text(title)
                .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : Color.white.opacity(0.82))
            Spacer()
            if let count {
                Text(count)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(selected ? HUDColor.luminousSky : Color.white.opacity(0.48))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? HUDColor.luminousSky.opacity(0.16) : Color.clear)
        )
    }

    private var toolbarBackground: some View {
        HStack(spacing: 10) {
            // Reserve exact slot for Compose button drawn in outer ZStack
            Color.clear.frame(width: Self.composeButtonRect.width, height: 28)
            ToolbarChipButton(title: "Archive", icon: "archivebox")
                .frame(width: 102, height: 28)
            ToolbarChipButton(title: "Reply", icon: "arrowshape.turn.up.left")
                .frame(width: 82, height: 28)
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.46))
                Text("Search Mail")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.46))
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(width: 196, height: 28)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75))
        }
        .padding(.horizontal, 24)
        .frame(height: Self.toolbarHeight)
        .background(Color(.sRGB, red: 0.108, green: 0.122, blue: 0.156))
    }

    private var messageList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(threads) { item in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(item.unread ? HUDColor.luminousSky : Color.clear)
                            .frame(width: 6.5, height: 6.5)
                        Text(item.sender)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.white)
                        Spacer()
                        Text(item.time)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.48))
                    }
                    Text(item.subject)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.90))
                        .padding(.leading, 12.5)
                    Text(item.snippet)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.white.opacity(0.56))
                        .lineLimit(2)
                        .padding(.leading, 12.5)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(item.selected ? HUDColor.luminousSky.opacity(0.16) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(item.selected ? HUDColor.luminousSky.opacity(0.28) : Color.clear, lineWidth: 0.75)
                )
            }
            Spacer()
        }
        .padding(10)
        .frame(width: 344)
        .background(Color(.sRGB, red: 0.098, green: 0.112, blue: 0.144))
    }

    private var messageDetail: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Friday launch checklist?")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color.white)
                HStack(spacing: 8) {
                    Circle()
                        .fill(LinearGradient(colors: [Color(.sRGB, red: 0.34, green: 0.64, blue: 0.98), Color(.sRGB, red: 0.28, green: 0.38, blue: 0.86)], startPoint: .top, endPoint: .bottom))
                        .frame(width: 28, height: 28)
                        .overlay(Text("SC").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.white))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sarah Chen")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.white)
                        Text("sarah@acme.dev · Today at 14:15")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.54))
                    }
                    Spacer()
                }
            }
            .padding(.top, 128) // Clean room for floating HUD in top-right without colliding with header

            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)

            VStack(alignment: .leading, spacing: 12) {
                Text("Hey Alex,")
                Text("Are we still on track for Friday's 10:00 AM launch? Marketing is finalizing the release post and asked for our latest metrics deck and rollout checklist.")
                Text("If everything looks green on your side, could you reply with the final summary so we can lock the announcement before 4 PM?")
                Text("Thanks!\nSarah")
            }
            .font(.system(size: 13))
            .lineSpacing(4)
            .foregroundStyle(Color.white.opacity(0.84))

            HStack(spacing: 8) {
                Image(systemName: "doc.text")
                    .font(.system(size: 12))
                    .foregroundStyle(HUDColor.luminousSky)
                Text("Launch_Checklist.pdf")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.90))
                Text("1.4 MB")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.46))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.white.opacity(0.11), lineWidth: 0.75))

            Spacer()
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Scene 2 Window: Staged Release Studio Workspace

private struct StagedReleaseStudioWindow: View {
    static let windowFrame = CGRect(x: 196, y: 146, width: 888, height: 524)
    static let targetButtonRect = CGRect(x: 752, y: 396, width: 198, height: 42)

    private struct CheckRow: Identifiable {
        let id: Int
        let title: String
        let detail: String
    }

    private let checks: [CheckRow] = [
        CheckRow(id: 0, title: "Apple Silicon build signed", detail: "Superdive 2.4.0 · Notarization verified"),
        CheckRow(id: 1, title: "Latency benchmark under budget", detail: "P50 182 ms · Local grounding warm"),
        CheckRow(id: 2, title: "Friday launch recap ready for Sarah", detail: "Deck + rollout checklist attached"),
    ]

    var body: some View {
        StagedWindowShell(frame: Self.windowFrame) {
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    HStack {
                        TrafficLights()
                        Spacer()
                        Text("Release Studio — Friday v2.4 Launch")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.84))
                        Spacer()
                        HStack(spacing: 6) {
                            Circle().fill(Color(.sRGB, red: 0.25, green: 0.84, blue: 0.48)).frame(width: 7, height: 7)
                            Text("Ready")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.76))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.white.opacity(0.07)))
                    }
                    .padding(.horizontal, 20)
                    .frame(height: 50)
                    .background(Color(.sRGB, red: 0.11, green: 0.125, blue: 0.16))

                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)

                    HStack(alignment: .top, spacing: 26) {
                        // Left checklist column
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Pre-Flight Checks")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color.white)

                            ForEach(checks) { item in
                                HStack(alignment: .top, spacing: 11) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 15))
                                        .foregroundStyle(HUDColor.luminousSky)
                                        .padding(.top, 1)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(Color.white.opacity(0.92))
                                        Text(item.detail)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(Color.white.opacity(0.54))
                                    }
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.045)))
                                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75))
                            }
                            Spacer()
                        }
                        .frame(width: 396)

                        // Right focused action canvas giving generous breathing room for arrow glow & click ripple.
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Dispatch Recap")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color.white)
                            Text("Sends the verified metrics summary and checklist to Sarah Chen and updates the team release channel.")
                                .font(.system(size: 12.5))
                                .lineSpacing(4)
                                .foregroundStyle(Color.white.opacity(0.64))
                            Spacer()
                        }
                        .padding(22)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color(.sRGB, red: 0.068, green: 0.082, blue: 0.112, opacity: 0.86))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
                        )
                    }
                    .padding(26)
                }

                // Exact-coordinate target button aligned to `targetButtonRect`.
                ToolbarChipButton(title: "Send Launch Recap", icon: "paperplane.fill", prominent: true)
                    .frame(width: Self.targetButtonRect.width, height: Self.targetButtonRect.height)
                    .offset(
                        x: Self.targetButtonRect.minX - Self.windowFrame.minX,
                        y: Self.targetButtonRect.minY - Self.windowFrame.minY
                    )
            }
        }
    }
}

// MARK: - Scene 3 Window: Staged Motion Studio Export Window

private struct StagedMotionExportWindow: View {
    static let windowFrame = CGRect(x: 80, y: 60, width: 1120, height: 556)
    static let exportProjectRect = CGRect(x: 988, y: 72, width: 148, height: 30)
    static let formatProResRect = CGRect(x: 244, y: 404, width: 162, height: 38)
    static let preset4KRect = CGRect(x: 566, y: 404, width: 138, height: 38)
    static let renderButtonRect = CGRect(x: 924, y: 468, width: 132, height: 38)

    var body: some View {
        StagedWindowShell(frame: Self.windowFrame) {
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    // Toolbar
                    HStack(spacing: 14) {
                        TrafficLights()
                        HStack(spacing: 7) {
                            Image(systemName: "film")
                                .font(.system(size: 12))
                                .foregroundStyle(HUDColor.luminousSky)
                            Text("Launch_Film_Master.mov")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Color.white.opacity(0.90))
                            Text("00:01:14:08")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.48))
                        }
                        .padding(.leading, 14)
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                    .frame(height: 54)
                    .background(Color(.sRGB, red: 0.11, green: 0.122, blue: 0.158))

                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)

                    // Top preview & timeline strip
                    HStack(spacing: 18) {
                        // Video frame preview
                        ZStack {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(LinearGradient(
                                    colors: [
                                        Color(.sRGB, red: 0.08, green: 0.16, blue: 0.28),
                                        Color(.sRGB, red: 0.07, green: 0.10, blue: 0.18),
                                        Color(.sRGB, red: 0.14, green: 0.12, blue: 0.26),
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ))
                            VStack(spacing: 8) {
                                FacetGlyph(seam: 1.2)
                                    .fill(Color.white.opacity(0.92))
                                    .frame(width: 28, height: 34)
                                    .shadow(color: HUDColor.luminousSky.opacity(0.55), radius: 10)
                                Text("Superdive 2.4 — Product Film")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(Color.white.opacity(0.86))
                            }
                        }
                        .frame(width: 340, height: 156)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                        )

                        // Multi-track timeline
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("TIMELINE")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Color.white.opacity(0.44))
                                Spacer()
                                Text("60 fps · Rec. 709")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(Color.white.opacity(0.50))
                            }
                            timelineTrack(label: "V2", segments: [(140, Color(.sRGB, red: 0.26, green: 0.56, blue: 0.94)), (210, Color(.sRGB, red: 0.34, green: 0.44, blue: 0.90)), (160, Color(.sRGB, red: 0.22, green: 0.62, blue: 0.86))])
                            timelineTrack(label: "V1", segments: [(280, Color(.sRGB, red: 0.18, green: 0.46, blue: 0.72)), (240, Color(.sRGB, red: 0.24, green: 0.48, blue: 0.78))])
                            timelineTrack(label: "A1", segments: [(530, Color(.sRGB, red: 0.18, green: 0.56, blue: 0.46))])
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, maxHeight: 156, alignment: .topLeading)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.035)))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75))
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 20)

                    // Lower Export Sheet Panel with clear space for Step 2 arrow & Step 3 Render ring
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 12))
                                .foregroundStyle(Color.white.opacity(0.70))
                            Text("Export Settings")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(Color.white)
                            Spacer()
                            Text("Destination: ~/Movies/Launch_Film_4K.mov")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.46))
                        }
                        Spacer()
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(.sRGB, red: 0.072, green: 0.084, blue: 0.114, opacity: 0.90))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
                    )
                    .padding(24)
                }

                // Exact-coordinate Step 1 control: "Export Project"
                ToolbarChipButton(title: "Export Project", icon: "square.and.arrow.up")
                    .frame(width: Self.exportProjectRect.width, height: Self.exportProjectRect.height)
                    .offset(
                        x: Self.exportProjectRect.minX - Self.windowFrame.minX,
                        y: Self.exportProjectRect.minY - Self.windowFrame.minY
                    )

                // Exact-coordinate Step 2 source control: "Format: ProRes"
                ToolbarChipButton(title: "Format: ProRes")
                    .frame(width: Self.formatProResRect.width, height: Self.formatProResRect.height)
                    .offset(
                        x: Self.formatProResRect.minX - Self.windowFrame.minX,
                        y: Self.formatProResRect.minY - Self.windowFrame.minY
                    )

                // Exact-coordinate Step 2 destination control: "4K 60fps"
                ToolbarChipButton(title: "4K 60fps")
                    .frame(width: Self.preset4KRect.width, height: Self.preset4KRect.height)
                    .offset(
                        x: Self.preset4KRect.minX - Self.windowFrame.minX,
                        y: Self.preset4KRect.minY - Self.windowFrame.minY
                    )

                // Exact-coordinate Step 3 control: "Render"
                ToolbarChipButton(title: "Render", icon: "play.fill", prominent: true)
                    .frame(width: Self.renderButtonRect.width, height: Self.renderButtonRect.height)
                    .offset(
                        x: Self.renderButtonRect.minX - Self.windowFrame.minX,
                        y: Self.renderButtonRect.minY - Self.windowFrame.minY
                    )
            }
        }
    }

    private func timelineTrack(label: String, segments: [(CGFloat, Color)]) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.46))
                .frame(width: 24, alignment: .leading)
            HStack(spacing: 6) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(segment.1.opacity(0.60))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(segment.1.opacity(0.90), lineWidth: 0.75)
                        )
                        .frame(width: segment.0, height: 24)
                }
                Spacer(minLength: 0)
            }
        }
    }
}

// MARK: - Scene 4 Window: Staged Mail Compose Window

private struct StagedMailComposeWindow: View {
    static let windowFrame = CGRect(x: 68, y: 78, width: 716, height: 590)
    static let sendButtonRect = CGRect(
        x: windowFrame.minX + 94,
        y: windowFrame.minY + 12,
        width: 92,
        height: 28
    )

    var body: some View {
        StagedWindowShell(frame: Self.windowFrame) {
            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 0) {
                    // Toolbar
                    HStack(spacing: 12) {
                        TrafficLights()
                        Color.clear.frame(width: Self.sendButtonRect.width + 18, height: 28)
                        HStack(spacing: 8) {
                            iconChip("paperclip")
                            iconChip("textformat")
                            iconChip("photo")
                        }
                        Spacer()
                        Text("New Message")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.76))
                    }
                    .padding(.horizontal, 20)
                    .frame(height: 52)
                    .background(Color(.sRGB, red: 0.11, green: 0.124, blue: 0.16))

                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)

                    // Recipient / Subject headers
                    VStack(spacing: 0) {
                        headerRow(label: "To:") {
                            Text("sarah@acme.dev")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3.5)
                                .background(Capsule().fill(HUDColor.luminousSky.opacity(0.24)))
                                .overlay(Capsule().strokeBorder(HUDColor.luminousSky.opacity(0.42), lineWidth: 0.75))
                        }
                        Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1).padding(.leading, 22)
                        headerRow(label: "Cc:") {
                            Text("launch-team@acme.dev")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Color.white.opacity(0.62))
                        }
                        Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1).padding(.leading, 22)
                        headerRow(label: "Subject:") {
                            Text("Friday launch recap & metrics")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.94))
                        }
                        Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1).padding(.leading, 22)
                        headerRow(label: "From:") {
                            Text("Alex Rivera <alex@acme.dev>")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Color.white.opacity(0.60))
                        }
                    }

                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)

                    // Drafted email body
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Hi Sarah —")
                        Text("Everything is green for Friday's launch. Deck and rollout checklist are attached.")
                        Text("Key highlights:\n• Apple Silicon DMG signed & notarized\n• Median reflex latency down 18% on macOS 26\n• Voice replies & floating subtitles enabled by default")
                        Text("Let me know if you want any last edits before 10:00 AM.\n\nBest,\nAlex")

                        HStack(spacing: 10) {
                            attachmentChip(name: "Friday_Launch_Deck.pdf", size: "2.4 MB")
                            attachmentChip(name: "Rollout_Checklist.md", size: "48 KB")
                        }
                        .padding(.top, 6)

                        Spacer()
                    }
                    .font(.system(size: 13.5))
                    .lineSpacing(4.5)
                    .foregroundStyle(Color.white.opacity(0.86))
                    .padding(24)
                }

                // Exact-coordinate Send button aligned to `sendButtonRect`.
                ToolbarChipButton(title: "Send", icon: "paperplane.fill", prominent: true)
                    .frame(width: Self.sendButtonRect.width, height: Self.sendButtonRect.height)
                    .offset(
                        x: Self.sendButtonRect.minX - Self.windowFrame.minX,
                        y: Self.sendButtonRect.minY - Self.windowFrame.minY
                    )
            }
        }
    }

    private func iconChip(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.76))
            .frame(width: 28, height: 26)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.07)))
    }

    private func headerRow<V: View>(label: String, @ViewBuilder value: () -> V) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12.5))
                .foregroundStyle(Color.white.opacity(0.48))
                .frame(width: 56, alignment: .trailing)
            value()
            Spacer()
        }
        .padding(.horizontal, 18)
        .frame(height: 38)
    }

    private func attachmentChip(name: String, size: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "doc.text")
                .font(.system(size: 11.5))
                .foregroundStyle(HUDColor.luminousSky)
            Text(name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.88))
            Text(size)
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.46))
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75))
    }
}

// MARK: - Scene 5 Window: Staged Calendar Window

private struct StagedCalendarWindow: View {
    static let windowFrame = CGRect(x: 68, y: 64, width: 1144, height: 590)

    private struct CalEvent: Identifiable {
        let id: Int
        let dayIndex: Int
        let startHour: CGFloat // relative to 10:00
        let duration: CGFloat
        let title: String
        let location: String
        let accent: Color
        let highlighted: Bool
    }

    private let days = ["Mon 21", "Tue 22", "Wed 23", "Thu 24", "Fri 25"]
    private let hours = ["10:00", "11:00", "12:00", "13:00", "14:00", "15:00", "16:00"]
    private let rowHeight: CGFloat = 66

    private let events: [CalEvent] = [
        CalEvent(id: 0, dayIndex: 0, startHour: 0.0, duration: 1.0, title: "Product Standup", location: "Room 2A",
                 accent: Color(.sRGB, red: 0.30, green: 0.62, blue: 0.96), highlighted: false),
        CalEvent(id: 1, dayIndex: 0, startHour: 1.5, duration: 1.0, title: "API Architecture", location: "Zoom",
                 accent: Color(.sRGB, red: 0.56, green: 0.44, blue: 0.94), highlighted: false),
        CalEvent(id: 2, dayIndex: 0, startHour: 5.0, duration: 1.2, title: "Design Review", location: "Studio B · Updated",
                 accent: HUDColor.luminousSky, highlighted: true),
        CalEvent(id: 3, dayIndex: 1, startHour: 0.5, duration: 1.2, title: "Sprint Planning", location: "Main Hall",
                 accent: Color(.sRGB, red: 0.30, green: 0.62, blue: 0.96), highlighted: false),
        CalEvent(id: 4, dayIndex: 1, startHour: 4.0, duration: 1.2, title: "User Interviews", location: "Research Lab",
                 accent: Color(.sRGB, red: 0.24, green: 0.78, blue: 0.54), highlighted: false),
        CalEvent(id: 5, dayIndex: 2, startHour: 1.0, duration: 1.5, title: "Launch Dry Run", location: "Studio A",
                 accent: Color(.sRGB, red: 0.56, green: 0.44, blue: 0.94), highlighted: false),
        CalEvent(id: 6, dayIndex: 3, startHour: 3.5, duration: 1.0, title: "Security Sign-off", location: "Zoom",
                 accent: Color(.sRGB, red: 0.30, green: 0.62, blue: 0.96), highlighted: false),
        CalEvent(id: 7, dayIndex: 4, startHour: 0.0, duration: 1.5, title: "Superdive v2.4 Launch", location: "All Hands",
                 accent: Color(.sRGB, red: 0.24, green: 0.78, blue: 0.54), highlighted: false),
    ]

    var body: some View {
        StagedWindowShell(frame: Self.windowFrame) {
            HStack(spacing: 0) {
                sidebar
                Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1)
                VStack(spacing: 0) {
                    toolbar
                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
                    weekHeader
                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
                    weekGrid
                }
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 20) {
            TrafficLights()
                .padding(.top, 18)
                .padding(.leading, 18)

            // Mini December calendar header
            VStack(alignment: .leading, spacing: 10) {
                Text("December 2026")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.white)
                HStack(spacing: 0) {
                    ForEach(Array(["M", "T", "W", "T", "F", "S", "S"].enumerated()), id: \.offset) { _, day in
                        Text(day)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.42))
                            .frame(maxWidth: .infinity)
                    }
                }
                VStack(spacing: 6) {
                    miniWeek([14, 15, 16, 17, 18, 19, 20], activeDay: 21)
                    miniWeek([21, 22, 23, 24, 25, 26, 27], activeDay: 21)
                    miniWeek([28, 29, 30, 31, 1, 2, 3], activeDay: 21)
                }
            }
            .padding(.horizontal, 16)

            VStack(alignment: .leading, spacing: 8) {
                Text("CALENDARS")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.42))
                calendarLegend(title: "Work", color: Color(.sRGB, red: 0.30, green: 0.62, blue: 0.96))
                calendarLegend(title: "Design", color: Color(.sRGB, red: 0.56, green: 0.44, blue: 0.94))
                calendarLegend(title: "Personal", color: Color(.sRGB, red: 0.24, green: 0.78, blue: 0.54))
            }
            .padding(.horizontal, 16)

            Spacer()
        }
        .frame(width: 212)
        .background(Color(.sRGB, red: 0.112, green: 0.126, blue: 0.164))
    }

    private func miniWeek(_ numbers: [Int], activeDay: Int) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(numbers.enumerated()), id: \.offset) { _, day in
                let isToday = day == activeDay
                Text("\(day)")
                    .font(.system(size: 11, weight: isToday ? .bold : .regular))
                    .foregroundStyle(isToday ? Color.black : Color.white.opacity(day <= 3 ? 0.30 : 0.78))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(isToday ? HUDColor.luminousSky : Color.clear))
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func calendarLegend(title: String, color: Color) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                .fill(color)
                .frame(width: 11, height: 11)
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(Color.white.opacity(0.84))
        }
    }

    private var toolbar: some View {
        HStack(spacing: 14) {
            Text("December 2026")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.white)

            HStack(spacing: 1) {
                Text("Day").padding(.horizontal, 10).padding(.vertical, 4).foregroundStyle(Color.white.opacity(0.62))
                Text("Week")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.14)))
                    .foregroundStyle(Color.white)
                Text("Month").padding(.horizontal, 10).padding(.vertical, 4).foregroundStyle(Color.white.opacity(0.62))
            }
            .font(.system(size: 12, weight: .medium))
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))

            HStack(spacing: 6) {
                Image(systemName: "chevron.left")
                Text("Today")
                Image(systemName: "chevron.right")
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.82))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.07)))

            Spacer()
        }
        .padding(.horizontal, 22)
        .frame(height: 50)
        .background(Color(.sRGB, red: 0.106, green: 0.120, blue: 0.154))
    }

    private var weekHeader: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 62)
            ForEach(Array(days.enumerated()), id: \.offset) { index, day in
                HStack(spacing: 5) {
                    Text(day)
                        .font(.system(size: 12, weight: index == 0 ? .semibold : .medium))
                        .foregroundStyle(index == 0 ? HUDColor.luminousSky : Color.white.opacity(0.74))
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 34)
        .background(Color(.sRGB, red: 0.100, green: 0.114, blue: 0.146))
    }

    private var weekGrid: some View {
        let gridWidth: CGFloat = Self.windowFrame.width - 213 - 62
        let colWidth = gridWidth / CGFloat(days.count)

        return ZStack(alignment: .topLeading) {
            // Hour rows
            VStack(spacing: 0) {
                ForEach(Array(hours.enumerated()), id: \.offset) { _, label in
                    HStack(alignment: .top, spacing: 0) {
                        Text(label)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.42))
                            .frame(width: 54, alignment: .trailing)
                            .padding(.trailing, 8)
                            .offset(y: -6)
                        Rectangle()
                            .fill(Color.white.opacity(0.07))
                            .frame(height: 0.75)
                    }
                    .frame(height: rowHeight, alignment: .top)
                }
            }
            .padding(.top, 10)

            // Vertical day dividers
            ForEach(0..<days.count, id: \.self) { col in
                Rectangle()
                    .fill(Color.white.opacity(0.06))
                    .frame(width: 0.75, height: rowHeight * CGFloat(hours.count))
                    .offset(x: 62 + CGFloat(col) * colWidth)
            }

            // Current time indicator at 14:22
            HStack(spacing: 0) {
                Circle()
                    .fill(Color(.sRGB, red: 0.98, green: 0.36, blue: 0.38))
                    .frame(width: 7, height: 7)
                Rectangle()
                    .fill(Color(.sRGB, red: 0.98, green: 0.36, blue: 0.38).opacity(0.85))
                    .frame(width: gridWidth, height: 1.5)
            }
            .offset(x: 58.5, y: 10 + 4.36 * rowHeight)

            // Calendar event blocks
            ForEach(events) { event in
                let x = 62 + CGFloat(event.dayIndex) * colWidth + 6
                let y = 10 + event.startHour * rowHeight + 2
                let width = colWidth - 12
                let height = event.duration * rowHeight - 5

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(event.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if event.highlighted {
                            Image(systemName: "sparkles")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(HUDColor.luminousSky)
                        }
                    }
                    HStack(spacing: 4) {
                        Image(systemName: event.highlighted ? "mappin.and.ellipse" : "video.fill")
                            .font(.system(size: 9.5))
                        Text(event.location)
                            .font(.system(size: 11))
                            .lineLimit(1)
                    }
                    .foregroundStyle(event.highlighted ? HUDColor.luminousSky : Color.white.opacity(0.72))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .frame(width: width, height: height, alignment: .topLeading)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(event.accent.opacity(event.highlighted ? 0.24 : 0.16))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(
                            event.accent.opacity(event.highlighted ? 0.82 : 0.42),
                            lineWidth: event.highlighted ? 1.5 : 0.75
                        )
                )
                .shadow(
                    color: event.highlighted ? HUDColor.luminousSky.opacity(0.32) : .clear,
                    radius: event.highlighted ? 10 : 0
                )
                .offset(x: x, y: y)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }
}
