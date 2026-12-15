import Foundation
import SkycloneCore
import SkycloneMac
import Synchronization
import Testing

// Setup's key path (KeyCenter, compiled in through AppUISharedKeyCenter.swift), its first task, and the debug strip's
// stats. KeyCenter's tests use a Keychain service of their own, so the user's real items are never read or touched.

/// Answers every key test with `status`, and remembers the requests.
private final class Endpoint: KeyTestTransport {
    private let requests = Mutex<[URLRequest]>([])
    private let status: Int

    init(status: Int) {
        self.status = status
    }

    var seen: [URLRequest] { requests.withLock { $0 } }

    func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.withLock { $0.append(request) }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data("{}".utf8), response)
    }
}

@MainActor
@Suite(.serialized) struct AppSetupKeyTests {
    let service = "com.haugas.superdive.tests.\(UUID().uuidString)"
    let key = "jev-test-0123456789abcdef"

    /// The CLI's lookup (`KeyStore()`), pointed at this test's service and blind to the environment and dev files.
    var cli: KeyStore { KeyStore(secrets: KeychainSecretStore(service: service), environment: [:], devFiles: []) }

    fileprivate func setup(_ endpoint: Endpoint) -> KeyCenter {
        KeyCenter(store: KeyStore(secrets: KeychainSecretStore(service: service), environment: [:], devFiles: [],
                                  transport: endpoint))
    }

    func removeTestItems() {
        for kind in KeyKind.allCases { try? KeychainSecretStore(service: service).delete(account: kind.account) }
    }

    /// Waits for the key test Setup starts after a save.
    func tested(_ keys: KeyCenter, _ kind: KeyKind) async -> KeyCenter.Entry {
        for _ in 0..<400 {
            guard keys.entry(kind).isTesting else { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return keys.entry(kind)
    }

    @Test func aKeyPastedInSetupIsTheKeyTheCLIUses() async {
        defer { removeTestItems() }
        let endpoint = Endpoint(status: 200)
        let keys = setup(endpoint)

        keys.save("  \(key)\n", for: .jev)

        #expect(cli.key(.jev) == key)
        #expect(cli.resolve(.jev)?.source == .keychain)
        #expect(cli.key(.elevenLabs) == nil)
        #expect(keys.hasRequiredKeys)
        #expect(keys.entry(.jev).masked == "••••••••cdef")
        // Saving tests the key against Jev's real endpoint at once.
        let entry = await tested(keys, .jev)
        #expect(entry.verified)
        #expect(entry.message == "Jev key works.")
        #expect(endpoint.seen.map(\.url?.absoluteString) == ["https://api.typesafe.ai/v1/models"])
        #expect(endpoint.seen.first?.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
    }

    @Test func anElevenLabsKeyIsTestedAgainstElevenLabs() async {
        defer { removeTestItems() }
        let endpoint = Endpoint(status: 200)
        let keys = setup(endpoint)

        keys.save(key, for: .elevenLabs)

        #expect(cli.key(.elevenLabs) == key)
        let entry = await tested(keys, .elevenLabs)
        #expect(entry.verified)
        #expect(endpoint.seen.map(\.url?.absoluteString) == ["https://api.elevenlabs.io/v1/models"])
        #expect(endpoint.seen.first?.value(forHTTPHeaderField: "xi-api-key") == key)
        // ElevenLabs is for voice only: the Jev key is still what Setup needs.
        #expect(!keys.hasRequiredKeys)
    }

    @Test func aRejectedKeyStaysSavedAndSaysWhy() async {
        defer { removeTestItems() }
        let keys = setup(Endpoint(status: 401))

        keys.save(key, for: .jev)

        let entry = await tested(keys, .jev)
        #expect(!entry.verified)
        #expect(entry.isError)
        #expect(entry.message == "Jev rejected this key. Copy it again from your Jev account.")
        #expect(cli.key(.jev) == key)
    }

    @Test func textThatIsNotAKeyIsNeverSaved() async {
        defer { removeTestItems() }
        let endpoint = Endpoint(status: 200)
        let keys = setup(endpoint)

        keys.save("copy the key from your dashboard", for: .jev)

        #expect(cli.key(.jev) == nil)
        #expect(keys.entry(.jev).isError)
        #expect(keys.entry(.jev).message == KeyFormatError.spaces.description)
        #expect(endpoint.seen.isEmpty)
    }

    @Test func setupNeverShowsTheKey() async {
        defer { removeTestItems() }
        let keys = setup(Endpoint(status: 200))

        keys.save(key, for: .jev)
        let entry = await tested(keys, .jev)

        for text in [entry.masked, entry.message, String(describing: entry)].compactMap(\.self) {
            #expect(!text.contains(key))
            #expect(!text.contains(String(key.prefix(12))))
        }
    }
}

@Suite struct AppSetupFirstTaskTests {
    @Test func theFirstTaskOnlyPointsAtTheAppleMenu() {
        let command = Grammar.parse(FirstTask.request, apps: ["Safari", "Music", "Calculator", "System Settings"])
        #expect(command == .point("the Apple menu"))
        // A point step circles its target and never clicks; the Grammar reads it, so no Brain is needed.
        #expect(command?.step.kind == .point)
    }
}

@Suite struct TaskStatsTests {
    let start = ContinuousClock.now

    func at(_ milliseconds: Int) -> ContinuousClock.Instant { start + .milliseconds(milliseconds) }

    @Test func everyDecisionUpdatesTheTimesAndTheCount() {
        var stats = TaskStats()
        let first = Timing(observe: .milliseconds(40), reflex: .milliseconds(250), act: .milliseconds(12))
        stats.receive(.timing(first), at: at(0))
        #expect(stats.decision == first)
        #expect(stats.decisions == 1)

        stats.receive(.timing(first), at: at(300))
        #expect(stats.decisions == 2)
        #expect(HUDCopy.decision(stats) == "#2 · observe 40 · reflex 250 · act 12 ms")
    }

    @Test func theBrainWaitEndsWithItsFirstStep() {
        var stats = TaskStats()
        let first = Plan(steps: [Step(kind: .openApp, app: "Mail")])
        let more = Plan(steps: [Step(kind: .openApp, app: "Mail"), Step(kind: .click, target: "the New Message button")])
        stats.receive(.state(.routing), at: at(0))
        stats.receive(.state(.planning), at: at(10))
        stats.receive(.plan(first), at: at(2_410))
        // The plan grows as steps stream in; that isn't the Brain's wait.
        stats.receive(.plan(more), at: at(3_000))
        #expect(stats.brain == .milliseconds(2_400))

        // A re-plan is a new turn with its own wait.
        stats.receive(.state(.planning), at: at(5_000))
        stats.receive(.plan(first), at: at(5_900))
        #expect(stats.brain == .milliseconds(900))
    }

    @Test func fastPathsHaveNoBrainWait() {
        var stats = TaskStats()
        stats.receive(.state(.routing), at: at(0))
        stats.receive(.plan(Plan(steps: [Step(kind: .point, target: "the Apple menu")])), at: at(2))
        #expect(stats.brain == nil)
        #expect(HUDCopy.waits(stats) == "brain – · step – ms")
    }

    @Test func stepsWithoutADecisionStillShowTheirTime() {
        var stats = TaskStats()
        stats.receive(.step(index: 0, Step(kind: .type, text: "84")), at: at(100))
        stats.receive(.stepFinished(index: 0), at: at(340))
        #expect(stats.step == .milliseconds(240))
        #expect(stats.decision == nil)
        #expect(HUDCopy.decision(stats) == "observe – · reflex – · act – ms")
    }

    @Test func usageArrivesAsRunsEndAndAddsUpAcrossCorrections() {
        var stats = TaskStats()
        #expect(stats.usage == nil)
        #expect(HUDCopy.jevUsage(stats.usage) == "jev –")

        stats.receive(.usage(Usage(input: 1_000, output: 30)), at: at(0))
        stats.receive(.usage(Usage(input: 204, output: 6)), at: at(10))
        #expect(stats.usage == Usage(input: 1_204, output: 36))
        #expect(HUDCopy.jevUsage(stats.usage) == "jev \(HUDCopy.usage(Usage(input: 1_204, output: 36)))")
    }

    @Test func aTaskWithoutJevCallsReportsZeroRatherThanNothing() {
        var stats = TaskStats()
        stats.receive(.usage(Usage()), at: at(0))
        #expect(stats.usage == Usage())
    }
}

// AppPreferences comes from AppUISharedSettingsStore.swift. SettingsStore saves it as this JSON in UserDefaults; the
// tests stay off the disk, since a test defaults suite leaves its plist behind.
@Suite struct DebugStripSettingTests {
    @Test func theDebugStripIsHiddenByDefault() throws {
        #expect(!AppPreferences().showDebugStrip)
        // Preferences saved before the strip existed still read as hidden.
        let older = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"listenToComputerAudio": true}"#.utf8))
        #expect(!older.showDebugStrip)
        #expect(older.listenToComputerAudio)
    }

    @Test func turningItOnIsRemembered() throws {
        var preferences = AppPreferences()
        preferences.showDebugStrip = true
        let saved = try JSONEncoder().encode(preferences)
        #expect(try JSONDecoder().decode(AppPreferences.self, from: saved).showDebugStrip)
    }
}
