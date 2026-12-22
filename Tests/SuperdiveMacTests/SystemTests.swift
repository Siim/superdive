import Foundation
import SuperdiveCore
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

    @Test func parenthesesAndPunctuationSeparators() {
        let withNightly = ["T3 Code (Nightly)", "Safari"]
        #expect(fuzzyMatchApp("T3 Code", in: withNightly) == "T3 Code (Nightly)")
        #expect(fuzzyMatchApp("T3 Code Nightly", in: withNightly) == "T3 Code (Nightly)")
        #expect(fuzzyMatchApp("T3 Code (Nightly)", in: withNightly) == "T3 Code (Nightly)")
        #expect(fuzzyMatchApp("T3 Code (Nightly).app", in: withNightly) == "T3 Code (Nightly)")
        #expect(fuzzyMatchApp("nightly", in: withNightly) == "T3 Code (Nightly)")

        // Exact/shorter "T3 Code" still beats "T3 Code (Nightly)" when both exist.
        let both = ["T3 Code (Nightly)", "T3 Code"]
        #expect(fuzzyMatchApp("T3 Code", in: both) == "T3 Code")
        #expect(fuzzyMatchApp("T3", in: both) == "T3 Code")
        #expect(fuzzyMatchApp("T3 Code Nightly", in: both) == "T3 Code (Nightly)")
        #expect(fuzzyMatchApp("T3 Code (Nightly)", in: both) == "T3 Code (Nightly)")

        // Punctuation-only queries normalize to empty and return nil.
        #expect(fuzzyMatchApp("()", in: withNightly) == nil)
        #expect(fuzzyMatchApp("---", in: withNightly) == nil)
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

    @Test func userAppsComeBeforeStockSystemApps() {
        let merged = InstalledApps.merge(
            running: ["Terminal", "Safari", "terminal"],
            userInstalled: ["Xcode", "T3 Code (Nightly)", "Spotify", "safari", "Telegram"],
            systemInstalled: ["Chess", "Freeform", "Grapher", "Migration Assistant", "Terminal", "System Settings"],
            limit: 254
        )
        #expect(merged == [
            "Terminal", "Safari",
            "Spotify", "T3 Code (Nightly)", "Telegram", "Xcode",
            "Chess", "Freeform", "Grapher", "Migration Assistant", "System Settings",
        ])
    }

    @Test func scanCategorizedFoldersSplitsUserFromSystemAndExcludesUtilitiesFromUser() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("superdive-installed-apps-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let appsDir = root.appendingPathComponent("Applications", isDirectory: true)
        let appsUtilsDir = appsDir.appendingPathComponent("Utilities", isDirectory: true)
        let nestedUserDir = appsDir.appendingPathComponent("Suite", isDirectory: true)
        let homeAppsDir = root.appendingPathComponent("UserApplications", isDirectory: true)
        let sysAppsDir = root.appendingPathComponent("SystemApplications", isDirectory: true)
        let sysUtilsDir = sysAppsDir.appendingPathComponent("Utilities", isDirectory: true)

        func makeApp(_ folder: URL, _ name: String) throws {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("\(name).app", isDirectory: true),
                                                    withIntermediateDirectories: true)
        }

        try makeApp(appsDir, "Spotify")
        try makeApp(appsDir, "T3 Code (Nightly)")
        try makeApp(appsDir, "Xcode")
        try makeApp(nestedUserDir, "SuiteHelper")
        try makeApp(homeAppsDir, "Telegram")
        try makeApp(appsUtilsDir, "TokenUtil")
        try makeApp(sysAppsDir, "Chess")
        try makeApp(sysAppsDir, "Freeform")
        try makeApp(sysUtilsDir, "Grapher")
        try makeApp(sysUtilsDir, "Migration Assistant")

        let scanned = InstalledApps.scanCategorizedFolders(
            userFolders: [appsDir, homeAppsDir],
            systemFolders: [sysAppsDir, appsUtilsDir, sysUtilsDir]
        )

        #expect(Set(scanned.user.keys) == ["spotify", "t3 code (nightly)", "xcode", "suitehelper", "telegram"])
        #expect(Set(scanned.system.keys) == ["tokenutil", "chess", "freeform", "grapher", "migration assistant"])
        #expect(Set(scanned.all.keys) == Set(scanned.user.keys).union(scanned.system.keys))

        let merged = InstalledApps.merge(
            running: ["Finder"],
            userInstalled: scanned.user.values.map { $0.deletingPathExtension().lastPathComponent },
            systemInstalled: scanned.system.values.map { $0.deletingPathExtension().lastPathComponent },
            limit: 254
        )
        #expect(merged == [
            "Finder",
            "Spotify", "SuiteHelper", "T3 Code (Nightly)", "Telegram", "Xcode",
            "Chess", "Freeform", "Grapher", "Migration Assistant", "TokenUtil",
        ])
    }

    @Test func userAppsAndSuperdiveFitInScribeBudgetEvenWith140PlusApps() {
        let userApps = [
            "Alacritty", "Alfred 5", "Antigravity", "Blender", "CapCut", "ChatGPT", "Claude", "Cursor", "Discord",
            "Docker", "Ghostty", "Hex Fiend", "iTerm", "Kite", "Linear", "LuLu", "MeetingBar", "Microsoft Excel",
            "Microsoft Teams", "MongoDB Compass", "Notion", "OBS", "Ollama", "Postman", "reMarkable", "SF Symbols",
            "Sketch", "Slack", "Sourcetree", "Spotify", "Stats", "Superdive", "Superscribe", "T3 Code (Nightly)",
            "Telegram", "TestFlight", "UTM", "VNC Viewer", "Xcode", "zoom.us",
        ]
        let stockSystemApps = [
            "Activity Monitor", "AirPort Utility", "App Store", "Audio MIDI Setup", "Automator",
            "Bluetooth File Exchange", "Books", "Calculator", "Calendar", "Chess", "Clock", "ColorSync Utility",
            "Console", "Contacts", "Dictionary", "Digital Color Meter", "Disk Utility", "FaceTime", "FindMy",
            "Font Book", "Freeform", "Games", "Grapher", "Home", "Image Capture", "Image Playground",
            "iPhone Mirroring", "Journal", "Launchpad", "Magnifier", "Mail", "Maps", "Messages",
            "Migration Assistant", "Mission Control", "Music", "News", "Notes", "Passwords", "Phone",
            "Photo Booth", "Photos", "Podcasts", "Preview", "Print Center", "QuickTime Player", "Reminders",
            "Screen Sharing", "Screenshot", "Script Editor", "Shortcuts", "Siri", "Stickies", "Stocks",
            "System Information", "System Settings", "Terminal", "TextEdit", "Time Machine", "Tips", "TV",
            "VoiceMemos", "VoiceOver Utility", "Weather",
        ] + (1...40).map { "Apple Stock Tool \($0)" }

        let merged = InstalledApps.merge(running: ["Finder", "Safari"], userInstalled: userApps,
                                         systemInstalled: stockSystemApps, limit: 254)
        #expect(merged.count >= 140)

        let spotifyIndex = merged.firstIndex(of: "Spotify")
        let t3Index = merged.firstIndex(of: "T3 Code (Nightly)")
        let xcodeIndex = merged.firstIndex(of: "Xcode")
        let chessIndex = merged.firstIndex(of: "Chess")
        let freeformIndex = merged.firstIndex(of: "Freeform")
        #expect(spotifyIndex != nil && chessIndex != nil && spotifyIndex! < chessIndex!)
        #expect(t3Index != nil && freeformIndex != nil && t3Index! < freeformIndex!)
        #expect(xcodeIndex != nil && chessIndex != nil && xcodeIndex! < chessIndex!)

        let keyterms = ScribeCodec.speechKeyterms(apps: merged)
        #expect(keyterms.first == "Superdive")
        #expect(keyterms.contains("T3 Code"))
        #expect(!keyterms.contains("T3 Code (Nightly)"))
        #expect(keyterms.contains("Spotify"))
        #expect(keyterms.contains("Telegram"))
        #expect(keyterms.contains("Xcode"))
        #expect(keyterms.count <= ScribeCodec.maxKeyterms)
        #expect(keyterms.reduce(0) { $0 + $1.count } <= ScribeCodec.maxKeytermCharactersTotal)
    }

    @Test func scanFoldersPrefersNewestVersionWhenTwoCopiesShareAName() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("superdive-dup-copy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let olderFolder = root.appendingPathComponent("FolderA-Older", isDirectory: true)
        let newerFolder = root.appendingPathComponent("FolderB-Newer", isDirectory: true)

        func makeVersionedApp(in folder: URL, shortVersion: String, buildVersion: String) throws -> URL {
            let appURL = folder.appendingPathComponent("SuperdiveDup.app", isDirectory: true)
            let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "CFBundleName": "SuperdiveDup",
                "CFBundleShortVersionString": shortVersion,
                "CFBundleVersion": buildVersion,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            return appURL
        }

        let olderApp = try makeVersionedApp(in: olderFolder, shortVersion: "1.0", buildVersion: "100")
        let newerApp = try makeVersionedApp(in: newerFolder, shortVersion: "2.0", buildVersion: "200")

        // Even when olderFolder is scanned first, the newer version wins.
        let scanned = InstalledApps.scanFolders([olderFolder, newerFolder])
        #expect(scanned["superdivedup"]?.standardizedFileURL == newerApp.standardizedFileURL)
        #expect(InstalledApps.isNewerAppBundle(newerApp, than: olderApp))
        #expect(!InstalledApps.isNewerAppBundle(olderApp, than: newerApp))
    }

    /// macOS keeps Safari on its own volume and puts a link to it, flagged hidden, in /Applications.
    @Test func anAppFlaggedHiddenIsFoundLikeSafari() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("superdive-hidden-\(UUID().uuidString)", isDirectory: true)
        defer { try? files.removeItem(at: root) }
        let shelf = root.appendingPathComponent("Applications", isDirectory: true)
        let elsewhere = root.appendingPathComponent("Cryptex/Surfer.app", isDirectory: true)
        try files.createDirectory(at: elsewhere.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        for name in ["Plain.app", ".Dotted.app", "Secret/Inner.app", "Suite/Part.app"] {
            try files.createDirectory(at: shelf.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let link = shelf.appendingPathComponent("Surfer.app")
        try files.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        // The flag goes on the link itself, as on Apple's, not on the app it points to.
        #expect(lchflags(link.path, UInt32(UF_HIDDEN)) == 0)
        #expect(chflags(shelf.appendingPathComponent("Secret").path, UInt32(UF_HIDDEN)) == 0)

        #expect(Set(InstalledApps.scanFolders([shelf]).keys) == ["plain", "surfer", "part"])
        // The real one, whether or not Safari is open now.
        let safari = try #require(InstalledApps.scanFolders()["safari"])
        #expect(Bundle(url: safari)?.bundleIdentifier == "com.apple.Safari")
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
