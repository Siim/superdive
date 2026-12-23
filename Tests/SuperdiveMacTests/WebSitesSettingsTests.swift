import Foundation
import Synchronization
import Testing
import struct SuperdiveCore.OwnSite

@MainActor
@Suite struct WebSitesSettingsTests {
    @Test func theUsersSitesAreKeptAndHandedToTheCommands() throws {
        let suite = "superdive.tests.sites.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let used = Mutex<[[OwnSite]]>([])
        let wiki = OwnSite(name: "wiki", address: "https://wiki.example.com/search?q={}")
        let settings = SettingsStore(defaults: defaults, useSites: { sites in used.withLock { $0.append(sites) } })
        settings.app.webSites = [wiki]
        settings.app.showInDock = true
        #expect(used.withLock { $0 } == [[], [wiki]], "at launch, and only when they change")
        _ = SettingsStore(defaults: defaults, useSites: { sites in used.withLock { $0.append(sites) } })
        #expect(used.withLock { $0.last } == [wiki])
    }

    @Test func brokenSitesLoseNoOtherSetting() throws {
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"showInDock":true,"webSites":[{"name":3}]}"#.utf8))
        #expect(decoded.webSites.isEmpty && decoded.showInDock)
        #expect(try JSONDecoder().decode(AppPreferences.self, from: Data("{}".utf8)).webSites.isEmpty)
    }

    /// A site needs no screen, key or permission, and an app with a site's name still starts as fast as before.
    @Test func sitesRunWithoutTheScreenAndAppsStayFast() async {
        #expect(await LiveSessionController.isMacCommand("open youtube", apps: ["Safari"]))
        #expect(await LiveSessionController.isMacCommand("ava allalaadimiste kaust", apps: ["Safari"]))
        #expect(await !LiveSessionController.isMacCommand("open spotify", apps: ["Safari", "Spotify"]))
        #expect(await LiveSessionController.isEyeFreeGrammarCommand("open spotify", apps: ["Safari", "Spotify"]))
        #expect(await !LiveSessionController.isEyeFreeGrammarCommand("open youtube", apps: ["Safari"]))
    }
}
