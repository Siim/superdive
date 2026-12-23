import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import struct SuperdiveCore.AppInfo
import enum SuperdiveCore.ConfirmMode
import struct SuperdiveCore.Frame
import enum SuperdiveCore.Outcome
import enum SuperdiveCore.PilotEvent
import struct SuperdiveCore.PilotSettings
import struct SuperdiveCore.Plan
import struct SuperdiveCore.ServiceSettings
import struct SuperdiveCore.Step
import struct SuperdiveCore.TargetWindow
import enum SuperdiveCore.Venue

@MainActor
@Suite struct AppBackgroundHUDTests {
    let session = HUDTestSession()
    let settings: SettingsStore
    let hud: HUDModel

    let calculator = TargetWindow(
        app: AppInfo(name: "Calculator", bundleID: "com.apple.calculator", pid: 5555),
        windowID: 101
    )

    init() {
        settings = SettingsStore(defaults: MemoryDefaults(suiteName: "superdive.tests.bghud.\(UUID().uuidString)")!)
        hud = HUDModel(session: session, settings: settings)
        hud.autoHides = false
        hud.endTyping = { _ in }
    }

    /// Creates a real valid PNG `Frame` in memory for testing `.preview(Frame)`.
    private func makePreviewFrame(width: Int = 120, height: Int = 80) throws -> Frame {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        let png = try #require(rep.representation(using: .png, properties: [:]))
        return Frame(
            sequence: 1, capturedAt: .now, image: png, format: .png,
            pixelSize: CGSize(width: width, height: height),
            displayFrame: CGRect(x: 100, y: 100, width: width, height: height)
        )
    }

    @Test func backgroundVenueShowsBackgroundCopyAndShowAppOnlyActivatesOnClick() async {
        session.frontApp = "Safari"
        let pressSeven = Step(kind: .click, target: "the 7 button")
        [
            PilotEvent.state(.routing),
            .venue(.background(calculator)),
            .state(.acting),
            .step(index: 0, pressSeven),
        ].forEach(hud.apply)

        #expect(hud.phase == .acting)
        #expect(hud.stripText == "Working in Calculator, behind your windows.")
        #expect(hud.showBackgroundAppTitle == "Show Calculator")
        #expect(session.shownBackgroundApps.isEmpty, "entering background mode must never activate the target app")

        // Waiting names the background target app, not the user's frontmost Safari.
        hud.apply(.state(.waiting))
        #expect(await Starved.eventually { hud.shownState == .waiting })
        #expect(hud.stripText == "Waiting for Calculator to load…")

        // Finishing shows "Done in Calculator." and offers "Show Calculator" without activating on its own.
        [PilotEvent.state(.done), .outcome(.done(nil))].forEach(hud.apply)
        #expect(hud.phase == .done)
        #expect(hud.stripText == "Done in Calculator.")
        #expect(hud.showBackgroundAppTitle == "Show Calculator")
        #expect(session.shownBackgroundApps.isEmpty, "finishing a background task must not activate the app automatically")

        // Clicking "Show Calculator" activates the exact TargetWindow.
        hud.showBackgroundApp()
        #expect(session.shownBackgroundApps == [calculator])

        // Dismissing clears the background target and button.
        hud.dismiss()
        #expect(hud.backgroundTarget == nil)
        #expect(hud.showBackgroundAppTitle == nil)
        hud.showBackgroundApp()
        #expect(session.shownBackgroundApps.count == 1)
    }

    @Test func switchingToForegroundRestoresForegroundCopyAndClearsShowApp() {
        [
            PilotEvent.state(.routing),
            .venue(.background(calculator)),
            .state(.acting),
        ].forEach(hud.apply)
        #expect(hud.stripText == "Working in Calculator, behind your windows.")

        hud.apply(.venue(.foreground))
        let click = Step(kind: .click, target: "the Send button")
        hud.apply(.step(index: 0, click))
        #expect(hud.backgroundTarget == nil)
        #expect(hud.showBackgroundAppTitle == nil)
        #expect(hud.stripText == click.summary)

        [PilotEvent.state(.done), .outcome(.done(nil))].forEach(hud.apply)
        #expect(hud.stripText == "Done.")
    }

    @Test func backgroundReviewCardDisplaysPreviewCropAndNeverCountsDown() throws {
        session.confirmMode = .countdown(.seconds(8))
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let preview = try makePreviewFrame(width: 140, height: 90)

        [
            PilotEvent.state(.routing),
            .venue(.background(calculator)),
            .state(.acting),
            .step(index: 0, send),
            .preview(preview),
            .confirm(send),
            .state(.confirming),
        ].forEach(hud.apply)

        #expect(hud.phase == .needsYou)
        #expect(hud.card == .review)
        #expect(hud.countdown == nil, "background review cards must never count down")
        #expect(hud.previewFrame == preview)
        let image = try #require(hud.previewImage)
        #expect(image.size == NSSize(width: 140, height: 90))

        // Render ReviewCard with and without the preview crop: the preview increases rendered height.
        let withPreviewRenderer = ImageRenderer(content: ReviewCard(model: hud).frame(width: HUDMetrics.taskWidth))
        withPreviewRenderer.scale = 1
        let withPreviewHeight = try #require(withPreviewRenderer.cgImage).height

        // Answering clears both review and preview crop.
        hud.answer(false)
        #expect(hud.previewFrame == nil)
        #expect(hud.previewImage == nil)
        #expect(session.calls.contains("answer false"))

        // Render the same review card without a preview crop to verify the preview was actually rendered above.
        [PilotEvent.confirm(send), .state(.confirming)].forEach(hud.apply)
        let withoutPreviewRenderer = ImageRenderer(content: ReviewCard(model: hud).frame(width: HUDMetrics.taskWidth))
        withoutPreviewRenderer.scale = 1
        let withoutPreviewHeight = try #require(withoutPreviewRenderer.cgImage).height
        #expect(withPreviewHeight > withoutPreviewHeight + 40, "ReviewCard should render the .preview crop image")
    }

    @Test func bringForwardCardAsksExplicitlyWithBringForwardAndNotNow() async {
        let rightClick = Step(kind: .rightClick, target: "the result display")
        let request = ForegroundRequest(step: rightClick, app: "Calculator", reason: "a right-click opens a menu")

        // ReviewGate.allowForeground waits explicitly and resolves on answer or cancel.
        let gate = ReviewGate()
        let asked = Task { await gate.allowForeground(rightClick, app: "Calculator", reason: "a right-click opens a menu") }
        #expect(await Starved.eventually { gate.isPending })
        #expect(gate.mode(ofRequest: 1) == .explicit)
        gate.answer(true)
        #expect(await asked.value == true)

        let cancelled = Task { await gate.allowForeground(rightClick, app: "Calculator", reason: "a right-click opens a menu") }
        #expect(await Starved.eventually { gate.isPending })
        gate.cancel()
        #expect(await cancelled.value == false, "an unanswered bring-forward card means no")

        // HUD displays the bring-forward card with "Bring forward" and "Not now", never a countdown.
        session.confirmMode = .countdown(.seconds(8))
        session.foregroundRequest = request
        [
            PilotEvent.state(.routing),
            .venue(.background(calculator)),
            .state(.confirming),
        ].forEach(hud.apply)

        #expect(hud.phase == .needsYou)
        #expect(hud.card == .review)
        #expect(hud.countdown == nil)
        #expect(hud.activeReview?.title == "This step needs Calculator in front: a right-click opens a menu. Bring it forward?")
        #expect(hud.activeReview?.approve == "Bring forward")
        #expect(hud.activeReview?.cancel == "Not now")

        hud.answer(false)
        #expect(session.calls == ["answer false"])
        #expect(session.foregroundRequest == nil)
    }
}

@MainActor
@Suite struct AppBackgroundSettingsTests {
    @Test func settingsStoreLoadsOlderUserDefaultsPayloadWithSafeBackgroundDefaults() throws {
        let suiteName = "superdive.tests.bgsettings.compat.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Persist an older pre-BG10 PilotSettings payload lacking the three background keys.
        let olderPayload = Data(#"{"maxSteps": 19, "slowTypingApps": ["com.example.slow"]}"#.utf8)
        defaults.set(olderPayload, forKey: SettingsStore.Keys.pilot)

        let store = SettingsStore(defaults: defaults)
        #expect(store.pilot.backgroundModeEnabled == false)
        #expect(store.pilot.allowPrivateBackgroundClicks == false)
        #expect(store.pilot.alwaysInFrontApps == [])
        #expect(store.pilot.maxSteps == 19)
        #expect(store.pilot.slowTypingApps == ["com.example.slow"])
    }

    @Test func settingsStorePersistsBackgroundSettingsAndPreservesThemOnThresholdReset() throws {
        let suiteName = "superdive.tests.bgsettings.persist.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SettingsStore(defaults: defaults)
        #expect(!store.pilot.backgroundModeEnabled)
        #expect(!store.pilot.allowPrivateBackgroundClicks)
        #expect(store.pilot.alwaysInFrontApps.isEmpty)

        store.pilot.backgroundModeEnabled = true
        store.pilot.allowPrivateBackgroundClicks = true
        store.pilot.alwaysInFrontApps = ["com.apple.Safari", "Final Cut Pro"]
        store.pilot.maxSteps = 40

        let reloaded = SettingsStore(defaults: defaults)
        #expect(reloaded.pilot.backgroundModeEnabled == true)
        #expect(reloaded.pilot.allowPrivateBackgroundClicks == true)
        #expect(reloaded.pilot.alwaysInFrontApps == ["com.apple.Safari", "Final Cut Pro"])

        reloaded.resetThresholds()
        #expect(reloaded.pilot.maxSteps == PilotSettings().maxSteps)
        #expect(reloaded.pilot.backgroundModeEnabled == true)
        #expect(reloaded.pilot.allowPrivateBackgroundClicks == true)
        #expect(reloaded.pilot.alwaysInFrontApps == ["com.apple.Safari", "Final Cut Pro"])
    }

    @Test func alwaysInFrontListHandlesSpacesCommasAndCaseInsensitiveDeduplication() {
        let initial = AlwaysInFrontList.adding("com.apple.Safari, Final Cut Pro", to: [])
        #expect(initial == ["com.apple.Safari", "Final Cut Pro"])

        let deduped = AlwaysInFrontList.adding("  final cut pro \n com.figma.Desktop , , ", to: initial)
        #expect(deduped == ["com.apple.Safari", "Final Cut Pro", "com.figma.Desktop"])

        let removed = AlwaysInFrontList.removing("Final Cut Pro", from: deduped)
        #expect(removed == ["com.apple.Safari", "com.figma.Desktop"])
    }

    @Test func feedbackReportCountsAlwaysInFrontAppsWithoutLeakingTheirNames() {
        var pilot = PilotSettings()
        pilot.backgroundModeEnabled = true
        pilot.allowPrivateBackgroundClicks = false
        pilot.alwaysInFrontApps = ["Secret App", "com.secret.internal"]
        let lines = FeedbackReport.settingsLines(pilot: pilot, service: ServiceSettings(), app: AppPreferences())
        let text = lines.joined(separator: "\n")
        #expect(lines.contains("background mode: on, private clicks off, always in front 2"))
        #expect(!text.contains("Secret App"))
        #expect(!text.contains("com.secret.internal"))
    }

    @Test func settingsViewAndSetupViewWireBackgroundControlsAndNote() throws {
        let settingsSource = try AppSource("Sources/Superdive/Settings/SettingsView.swift")
        let section = try #require(settingsSource.body(of: "private var backgroundSection"))
        #expect(section.contains("$settings.pilot.backgroundModeEnabled"))
        #expect(section.contains("$settings.pilot.allowPrivateBackgroundClicks"))
        #expect(section.contains("$settings.pilot.alwaysInFrontApps"))
        // Private clicks: the switch only where their self-test has its fixture, else the reason.
        let shown = try #require(section.range(of: "if Self.canTestPrivateClicks {"))
        let toggle = try #require(section.range(of: "$settings.pilot.allowPrivateBackgroundClicks"))
        let reason = try #require(section.range(of: "Text(Self.privateClicksUnavailable)"))
        #expect(shown.lowerBound < toggle.lowerBound && toggle.lowerBound < reason.lowerBound)
        #expect(settingsSource.text.contains("canTestPrivateClicks = FixtureSelfTestRunner().hasFixture"))

        let setupSource = try AppSource("Sources/Superdive/Setup/SetupView.swift")
        #expect(setupSource.text.contains("SetupCopy.backgroundNote"))
        #expect(SetupCopy.backgroundNote.contains("off by default"))
    }
}
