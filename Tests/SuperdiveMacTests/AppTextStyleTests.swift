import Foundation
import Testing
import struct SuperdiveCore.OnScreenTextStyle
import enum SuperdiveCore.PilotEvent
import struct SuperdiveCore.PilotSettings
import struct SuperdiveCore.ServiceSettings
import struct SuperdiveCore.StyleColor
import struct SuperdiveCore.TypedTexts
@testable import superdive_cli

@Suite struct AppTextStylePersistenceTests {
    @Test func appPreferencesRoundTripAndBackwardCompatibleDecoding() throws {
        // Old saved preferences without textStyle decode cleanly to defaults.
        let legacyJSON = #"{"listenToComputerAudio": true, "showDebugStrip": true}"#
        let legacy = try JSONDecoder().decode(AppPreferences.self, from: Data(legacyJSON.utf8))
        #expect(legacy.textStyle == OnScreenTextStyle())
        #expect(legacy.textStyle.isDefault)
        #expect(legacy.listenToComputerAudio)
        #expect(legacy.showDebugStrip)

        // Corrupted textStyle falls back to defaults without losing other preferences.
        let corruptJSON = #"{"showInDock": true, "textStyle": "not-an-object"}"#
        let recovered = try JSONDecoder().decode(AppPreferences.self, from: Data(corruptJSON.utf8))
        #expect(recovered.showInDock)
        #expect(recovered.textStyle.isDefault)

        // Full round-trip preserves colors and size.
        var prefs = AppPreferences()
        prefs.textStyle = OnScreenTextStyle(textColor: .yellow, backgroundColor: .black, fontSize: 20)
        let saved = try JSONEncoder().encode(prefs)
        let reloaded = try JSONDecoder().decode(AppPreferences.self, from: saved)
        #expect(reloaded.textStyle == prefs.textStyle)
    }

    @MainActor
    @Test func settingsStorePersistsAcrossRelaunchesAndResetsToDefaults() throws {
        let suite = "superdive.tests.textstyle.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = SettingsStore(defaults: defaults)
        #expect(first.app.textStyle.isDefault)
        let styled = OnScreenTextStyle(textColor: .white, backgroundColor: .navy, fontSize: 18)
        first.app.textStyle = styled

        // Simulate relaunch with a new SettingsStore reading the same UserDefaults.
        let relaunched = SettingsStore(defaults: defaults)
        #expect(relaunched.app.textStyle == styled)

        // Reset restores nil/defaults and persists across another relaunch.
        relaunched.resetTextStyle()
        #expect(relaunched.app.textStyle == OnScreenTextStyle())
        #expect(relaunched.app.textStyle.textColor == nil)
        #expect(relaunched.app.textStyle.backgroundColor == nil)
        #expect(relaunched.app.textStyle.fontSize == nil)
        #expect(SettingsStore(defaults: defaults).app.textStyle.isDefault)
    }

    @MainActor
    @Test func pilotSetupForwardsTextStyleToPilot() async throws {
        actor CapturingPilot: PilotSettingsTarget {
            var style: OnScreenTextStyle?
            func update(_ settings: PilotSettings) {}
            func update(instructions: String?) {}
            func update(textStyle: OnScreenTextStyle) { style = textStyle }
        }
        let suite = "superdive.tests.textstyle.setup.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults)
        let custom = OnScreenTextStyle(textColor: .yellow, backgroundColor: .black, fontSize: 22)
        store.app.textStyle = custom

        let pilot = CapturingPilot()
        await store.pilotSetup.apply(to: pilot)
        #expect(await pilot.style == custom)
    }

    @Test func feedbackEventTraceAndCLIHandleTextStyleEvents() {
        let custom = OnScreenTextStyle(textColor: .yellow, backgroundColor: .black, fontSize: 18)
        #expect(FeedbackLog.line(.textStyle(OnScreenTextStyle())) == "text style default")
        #expect(FeedbackLog.line(.textStyle(custom)) == "text style custom")

        var app = AppPreferences()
        #expect(FeedbackReport.settingsLines(pilot: PilotSettings(), service: ServiceSettings(), app: app)
            .contains("text style: default"))
        app.textStyle = custom
        #expect(FeedbackReport.settingsLines(pilot: PilotSettings(), service: ServiceSettings(), app: app)
            .contains("text style: custom"))

        var typedTrace = TypedTexts()
        #expect(EventTrace.line(.textStyle(custom), typed: &typedTrace) == "text style: text yellow, bg black, 18 pt")
        var typedCLI = TypedTexts()
        #expect(EventText.line(.textStyle(custom), typed: &typedCLI) == "  style: text yellow, bg black, 18 pt")
    }
}
