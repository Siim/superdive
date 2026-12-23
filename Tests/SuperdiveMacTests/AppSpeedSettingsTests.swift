import Foundation
import SuperdiveCore
import SuperdiveMac
import Testing

// AppPreferences, SettingsStore and PilotSetup come from AppUISharedSettingsStore.swift.

@Suite struct AppSpeedPreferencesTests {
    @Test func balancedIsTheDefaultActionSpeed() throws {
        #expect(AppPreferences().actionSpeed == .balanced)
        let empty = try JSONDecoder().decode(AppPreferences.self, from: Data("{}".utf8))
        #expect(empty.actionSpeed == .balanced)
    }

    @Test func legacyCursorSpeedMigratesCleanlyToActionSpeed() throws {
        let slow = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"cursorSpeed":"slow"}"#.utf8))
        #expect(slow.actionSpeed == .deliberate)

        let fast = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"cursorSpeed":"fast"}"#.utf8))
        #expect(fast.actionSpeed == .balanced)

        let instant = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"cursorSpeed":"instant"}"#.utf8))
        #expect(instant.actionSpeed == .fast)

        // When both keys exist, the newer `actionSpeed` wins.
        let both = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"actionSpeed":"deliberate","cursorSpeed":"instant"}"#.utf8))
        #expect(both.actionSpeed == .deliberate)

        // An unknown future `actionSpeed` falls back to `.balanced` without dropping other preferences.
        let unknown = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"actionSpeed":"teleport","showDebugStrip":true}"#.utf8))
        #expect(unknown.actionSpeed == .balanced)
        #expect(unknown.showDebugStrip)

        // Round-trip every ActionSpeed value.
        for speed in ActionSpeed.allCases {
            var prefs = AppPreferences()
            prefs.actionSpeed = speed
            let decoded = try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(prefs))
            #expect(decoded.actionSpeed == speed)
        }
    }

    @MainActor
    @Test func settingsStoreMigratesLegacyUserDefaultsAndAppliesPresetToPilotSetup() throws {
        let suite = "superdive.tests.speed.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Seed legacy UserDefaults blobs (old `cursorSpeed` and `ServiceSettings` without `speedPreset`).
        defaults.set(Data(#"{"cursorSpeed":"slow","customInstructions":"Use Apple Mail"}"#.utf8),
                     forKey: SettingsStore.Keys.app)
        defaults.set(Data(#"{"brain":"claude-code","brainModel":"claude-opus-5-5","brainEffort":"high"}"#.utf8),
                     forKey: SettingsStore.Keys.service)

        let store = SettingsStore(defaults: defaults)
        #expect(store.app.actionSpeed == .deliberate)
        #expect(store.service.speedPreset == .custom)
        #expect(store.service.effectiveBrainModel == "claude-opus-5-5")
        #expect(store.service.effectiveBrainEffort == "high")

        // Switching to `.fastest` updates `pilotSetup` without clobbering stored custom overrides.
        store.service.speedPreset = .fastest
        #expect(store.pilotSetup.settings.locateDetail == .glance)
        #expect(store.pilotSetup.settings.settleTimeout == SpeedPreset.fastestSettleTimeout)
        #expect(store.pilotSetup.instructions == "Use Apple Mail")
        #expect(store.service.effectiveBrainModel == "claude-haiku-5-5")

        // Switching back to `.custom` restores the custom overrides.
        store.service.speedPreset = .custom
        #expect(store.service.effectiveBrainModel == "claude-opus-5-5")
        #expect(store.service.effectiveBrainEffort == "high")
        #expect(store.pilotSetup.settings.locateDetail == .look)
        #expect(store.pilotSetup.settings.settleTimeout == PilotSettings().settleTimeout)

        // Editing model or effort while on `.default` switches to `.custom`.
        store.service.speedPreset = .default
        store.setCustomBrainModel("claude-haiku-5-5")
        #expect(store.service.speedPreset == .custom)
        #expect(store.service.brainModel == "claude-haiku-5-5")

        store.service.speedPreset = .fastest
        store.setCustomBrainEffort("medium")
        #expect(store.service.speedPreset == .custom)
        #expect(store.service.brainModel == "claude-haiku-5-5")
        #expect(store.service.brainEffort == "medium")

        store.service.speedPreset = .default
        store.setCustomSettleQuietDuration(.milliseconds(65))
        #expect(store.service.speedPreset == .custom)
        #expect(store.service.effectiveSettleQuietDuration == .milliseconds(65))

        // Persisted in UserDefaults and reloaded cleanly.
        let reloaded = SettingsStore(defaults: defaults)
        #expect(reloaded.app.actionSpeed == .deliberate)
        #expect(reloaded.service.speedPreset == .custom)
        #expect(reloaded.service.effectiveSettleQuietDuration == .milliseconds(65))
    }

    @Test func settingsViewExposesSegmentedSpeedPickersAndNextTaskFooter() throws {
        let view = try AppSource("Sources/Superdive/Settings/SettingsView.swift")
        let speed = try #require(view.body(of: "private var speedSection"))
        #expect(speed.contains("Picker(\"Speed preset\", selection: $settings.service.speedPreset)"))
        #expect(speed.contains("ForEach(SpeedPreset.allCases"))
        #expect(speed.contains("Picker(\"Action speed\", selection: $settings.app.actionSpeed)"))
        #expect(speed.contains("ForEach(ActionSpeed.allCases"))
        #expect(speed.contains(".pickerStyle(.segmented)"))
        #expect(speed.contains("Applies to the next task"))
    }
}
