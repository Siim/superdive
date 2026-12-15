import Foundation
import Testing
@testable import SuperdiveMac

@Suite struct FuzzyAppMatchTests {
    let apps = [
        "Google Chrome", "Google Chrome Canary", "Safari", "Notes", "Notion", "Calculator", "Calendar",
        "Microsoft Word", "Microsoft Excel", "Visual Studio Code", "System Settings", "Finder", "Mail",
        "Mailspring", "Xcode", "Font Book",
    ]

    @Test(arguments: [
        ("safari", "Safari"), ("SAFARI", "Safari"), ("Safari.app", "Safari"), ("  notes ", "Notes"),
        ("mail", "Mail"), ("calc", "Calculator"), ("xco", "Xcode"),
        ("chrome", "Google Chrome"), ("google chrome", "Google Chrome"), ("chrome canary", "Google Chrome Canary"),
        ("word", "Microsoft Word"), ("vs code", nil), ("visual studio", "Visual Studio Code"), ("code", "Visual Studio Code"),
        ("settings", "System Settings"), ("system settings.app", "System Settings"), ("mailspr", "Mailspring"),
        ("font", "Font Book"), ("book", "Font Book"),
    ] as [(String, String?)])
    func matches(query: String, expected: String?) {
        #expect(fuzzyMatchApp(query, in: apps) == expected)
    }

    @Test func ambiguityIsNil() {
        #expect(fuzzyMatchApp("no", in: apps) == nil, "Notes and Notion")
        #expect(fuzzyMatchApp("ca", in: apps) == nil, "Calculator and Calendar")
        #expect(fuzzyMatchApp("microsoft", in: apps) == nil, "Word and Excel")
    }

    @Test func exactBeatsPrefix() {
        #expect(fuzzyMatchApp("mail", in: ["Mailspring", "Mail"]) == "Mail")
    }

    @Test func emptyAndUnknown() {
        #expect(fuzzyMatchApp("", in: apps) == nil)
        #expect(fuzzyMatchApp(".app", in: apps) == nil)
        #expect(fuzzyMatchApp("photoshop", in: apps) == nil)
        #expect(fuzzyMatchApp("safari", in: []) == nil)
    }

    @Test func diacriticsAndDuplicates() {
        #expect(fuzzyMatchApp("resume", in: ["Résumé Builder"]) == "Résumé Builder")
        #expect(fuzzyMatchApp("safari", in: ["Safari", "safari"]) == "Safari")
    }
}

@Suite struct InstalledAppsTests {
    @Test func runningFirstThenAlphabeticalDedupedAndCapped() {
        let merged = InstalledApps.merge(running: ["Xcode", "Safari", "Xcode"],
                                         installed: ["Notes", "safari", "Calculator", "App Store", "Zoom"], limit: 5)
        #expect(merged == ["Xcode", "Safari", "App Store", "Calculator", "Notes"])
    }

    @Test func capOf254() {
        let installed = (0..<400).map { "App \($0)" }
        #expect(InstalledApps.merge(running: [], installed: installed, limit: 254).count == 254)
    }
}

@Suite struct PermissionTests {
    @Test(arguments: [
        (Permission.screenRecording, "Privacy_ScreenCapture"),
        (.accessibility, "Privacy_Accessibility"),
        (.postEvents, "Privacy_Accessibility"),
        (.inputMonitoring, "Privacy_ListenEvent"),
        (.microphone, "Privacy_Microphone"),
    ])
    func settingsURLs(permission: Permission, anchor: String) {
        let url = Permissions.settingsURL(for: permission)
        #expect(url.absoluteString == "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
        #expect(url.scheme == "x-apple.systempreferences")
    }

    @Test func everyPermissionExplainsItself() {
        for permission in Permission.allCases {
            #expect(!permission.title.isEmpty)
            #expect(!permission.reason.isEmpty)
        }
        #expect(Permission.postEvents.title == Permission.accessibility.title, "granted in the same System Settings list")
    }
}
