import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct BackgroundSettingsTests {
    @Test func backgroundModeSettingsDefaultToSafeOffAndEmpty() {
        let settings = PilotSettings()
        #expect(settings.backgroundModeEnabled == false)
        #expect(settings.allowPrivateBackgroundClicks == false)
        #expect(settings.alwaysInFrontApps == [])
    }

    @Test func backgroundModeSettingsRoundTripThroughJSON() throws {
        var settings = PilotSettings()
        settings.backgroundModeEnabled = true
        settings.allowPrivateBackgroundClicks = true
        settings.alwaysInFrontApps = ["com.apple.Safari", "Final Cut Pro"]

        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(PilotSettings.self, from: encoded)
        #expect(decoded == settings)
        #expect(decoded.backgroundModeEnabled == true)
        #expect(decoded.allowPrivateBackgroundClicks == true)
        #expect(decoded.alwaysInFrontApps == ["com.apple.Safari", "Final Cut Pro"])
    }

    @Test func olderSavedSettingsDecodeWithBackgroundDefaults() throws {
        // An empty payload (predating every setting).
        let minimal = try JSONDecoder().decode(PilotSettings.self, from: Data("{}".utf8))
        #expect(minimal.backgroundModeEnabled == false)
        #expect(minimal.allowPrivateBackgroundClicks == false)
        #expect(minimal.alwaysInFrontApps == [])

        // A realistic pre-BG10 saved PilotSettings JSON lacking all three background keys.
        let olderJSON = """
        {
          "visibleThreshold": 0.65,
          "boxConfidence": 0.5,
          "readyThreshold": 0.75,
          "doneThreshold": 0.85,
          "notDoneThreshold": 0.25,
          "riskThreshold": 0.35,
          "routeThreshold": 0.92,
          "singleThreshold": 0.72,
          "refineBelow": 0.04,
          "maxSteps": 15,
          "maxRetries": 2,
          "maxReplans": 1,
          "maxTurns": 5,
          "approval": { "countdown": { "seconds": 10 } },
          "deepEffort": "high",
          "sensitiveApps": ["com.apple.Terminal"],
          "slowTypingApps": ["com.example.slow"]
        }
        """
        let decoded = try JSONDecoder().decode(PilotSettings.self, from: Data(olderJSON.utf8))
        #expect(decoded.backgroundModeEnabled == false)
        #expect(decoded.allowPrivateBackgroundClicks == false)
        #expect(decoded.alwaysInFrontApps == [])
        // Existing saved settings are preserved intact.
        #expect(decoded.maxSteps == 15)
        #expect(decoded.approval == .countdown(seconds: 10))
        #expect(decoded.sensitiveApps == ["com.apple.Terminal"])
        #expect(decoded.slowTypingApps == ["com.example.slow"])
    }

    @Test func keepsInFrontMatchesBundleIDsSubBundlesAndAppNames() {
        var settings = PilotSettings()
        settings.alwaysInFrontApps = ["com.example.DesignApp", "  Final Cut Pro  ", ""]

        #expect(settings.keepsInFront(AppInfo(name: "DesignApp", bundleID: "com.example.DesignApp")))
        #expect(settings.keepsInFront(AppInfo(name: "DesignApp", bundleID: "COM.EXAMPLE.DESIGNAPP")))
        #expect(settings.keepsInFront(AppInfo(name: "Helper", bundleID: "com.example.DesignApp.Helper")))
        #expect(settings.keepsInFront(AppInfo(name: "final cut pro", bundleID: "com.apple.FinalCut")))
        #expect(!settings.keepsInFront(AppInfo(name: "Calculator", bundleID: "com.apple.calculator")))
        #expect(!settings.keepsInFront(AppInfo(name: "DesignApp2", bundleID: "com.example.DesignApp2")))
        #expect(!settings.keepsInFront(AppInfo(name: "", bundleID: nil)), "an empty entry is no app")
    }
}
