import Foundation
import SuperdiveMac
import Synchronization
import Testing
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import struct SuperdiveCore.BrainRequest
import protocol SuperdiveCore.HarnessBrain
import enum SuperdiveCore.HarnessKind
import enum SuperdiveCore.HarnessStatus
import protocol SuperdiveCore.HTTPTransport
import struct SuperdiveCore.Plan
import struct SuperdiveCore.ServiceSettings
import enum SuperdiveCore.SuperdiveError

// Issue #39: a fresh app launch must not eagerly spawn a warm Brain CLI process (which macOS attributes to Superdive
// for Local Network privacy). LiveSessionController is compiled in through AppUISharedLiveSessionController.swift.

private final class SpyBrain: HarnessBrain {
    let kind: HarnessKind
    private let state = Mutex<(prewarms: Int, shutdowns: Int)>((0, 0))

    init(kind: HarnessKind) { self.kind = kind }

    var prewarms: Int { state.withLock { $0.prewarms } }
    var shutdowns: Int { state.withLock { $0.shutdowns } }

    func plan(_ request: BrainRequest) async throws -> Plan { Plan(steps: []) }
    func status() async -> HarnessStatus { .ready(version: "test") }
    func prewarm() async { state.withLock { $0.prewarms += 1 } }
    func shutdown() async { state.withLock { $0.shutdowns += 1 } }
}

private final class SpyTransport: HTTPTransport {
    private let count = Mutex(0)
    var requests: Int { count.withLock { $0 } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        count.withLock { $0 += 1 }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data("{}".utf8), response)
    }
}

private final class LaunchMemorySecrets: SecretStore {
    private let values = Mutex<[String: String]>([:])
    init(_ initial: [String: String] = [:]) { values.withLock { $0 = initial } }
    func read(account: String) throws -> String? { values.withLock { $0[account] } }
    func write(_ secret: String, account: String) throws { values.withLock { $0[account] = secret } }
    func delete(account: String) throws { _ = values.withLock { $0.removeValue(forKey: account) } }
}

private final class LaunchSpy: Sendable {
    private let brainsStorage = Mutex<[SpyBrain]>([])
    private let serviceWarmUpsStorage = Mutex(0)
    let transport = SpyTransport()

    var brains: [SpyBrain] { brainsStorage.withLock { $0 } }
    var serviceWarmUps: Int { serviceWarmUpsStorage.withLock { $0 } }

    func makeBrain(_ service: ServiceSettings?) -> any HarnessBrain {
        let spy = SpyBrain(kind: service?.brain ?? .claudeCode)
        brainsStorage.withLock { $0.append(spy) }
        return spy
    }

    func recordServiceWarmUp() {
        serviceWarmUpsStorage.withLock { $0 += 1 }
    }
}

private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await MainActor.run(body: condition) { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await MainActor.run(body: condition)
}

@MainActor
@Suite struct AppLaunchTests {
    private func makeFixture(jevKey: String?) throws -> (
        controller: LiveSessionController,
        settings: SettingsStore,
        spy: LaunchSpy,
        cleanup: () -> Void
    ) {
        let suite = "superdive.tests.launch.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let secrets = LaunchMemorySecrets(jevKey.map { [KeyKind.jev.account: $0] } ?? [:])
        let keys = KeyStore(secrets: secrets, environment: [:], devFiles: [])
        let spy = LaunchSpy()
        let mlxDir = FileManager.default.temporaryDirectory
            .appending(path: "superdive-launch-test-mlx-\(UUID().uuidString)", directoryHint: .isDirectory)
        let controller = LiveSessionController(
            settings: settings, keys: keys,
            makeBrain: { spy.makeBrain($0) },
            jevTransport: spy.transport,
            mlxManager: MLXModelManager(modelsRootURL: mlxDir),
            warmUpServices: { _ in spy.recordServiceWarmUp() }, signals: .quiet)
        return (controller, settings, spy, {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: mlxDir)
        })
    }

    @Test(arguments: [nil, "jev-test-0123456789abcdef"])
    func launchDoesNotEagerlySpawnOrPrewarmTheBrain(jevKey: String?) async throws {
        let fixture = try makeFixture(jevKey: jevKey)
        defer { fixture.cleanup() }

        fixture.controller.start(hudFrame: HUDFrameBox())
        // Give any accidental launch Task a chance to run.
        try? await Task.sleep(for: .milliseconds(50))

        #expect(fixture.spy.brains.isEmpty, "no Brain created on launch")
        #expect(fixture.spy.serviceWarmUps == 0, "no service warm-up on launch")
        #expect(fixture.spy.transport.requests == 0, "no Jev requests on launch")
    }

    @Test func prewarmWithoutAJevKeyDoesNotStartTheBrain() async throws {
        let fixture = try makeFixture(jevKey: nil)
        defer { fixture.cleanup() }

        fixture.controller.start(hudFrame: HUDFrameBox())
        fixture.controller.prewarm()
        try? await Task.sleep(for: .milliseconds(50))

        #expect(fixture.spy.brains.isEmpty)
        #expect(fixture.spy.serviceWarmUps == 0)
        #expect(fixture.spy.transport.requests == 0)
    }

    @Test func firstPrewarmWarmsServicesAndTheBrainOnce() async throws {
        let fixture = try makeFixture(jevKey: "jev-test-0123456789abcdef")
        defer { fixture.cleanup() }

        fixture.controller.start(hudFrame: HUDFrameBox())
        #expect(fixture.spy.brains.isEmpty)

        // First use (Talk / Type shortcut): warms services and the Brain's spare once.
        fixture.controller.prewarm()
        let warmed = await waitUntil {
            fixture.spy.serviceWarmUps == 1 && fixture.spy.brains.first?.prewarms == 1
        }
        #expect(warmed)
        #expect(fixture.spy.brains.count == 1)

        // A second shortcut press right away does not rebuild or re-prewarm.
        fixture.controller.prewarm()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fixture.spy.brains.count == 1)
        #expect(fixture.spy.brains[0].prewarms == 1)
        #expect(fixture.spy.serviceWarmUps == 1)
        #expect(fixture.spy.transport.requests == 0)
    }

    @Test func switchingBrainRetiresTheOldSpareAndWarmsTheNewOne() async throws {
        let fixture = try makeFixture(jevKey: "jev-test-0123456789abcdef")
        defer { fixture.cleanup() }

        fixture.controller.start(hudFrame: HUDFrameBox())
        fixture.controller.prewarm()
        #expect(await waitUntil { fixture.spy.brains.first?.prewarms == 1 })

        fixture.settings.selectHarness(.codex)
        fixture.controller.prewarm()
        let switched = await waitUntil {
            let brains = fixture.spy.brains
            return brains.count == 2 && brains[0].shutdowns == 1 && brains[1].kind == .codex && brains[1].prewarms == 1
        }
        #expect(switched)
        #expect(fixture.spy.serviceWarmUps == 2)
    }

    @Test func appModelLaunchDoesNotPrewarmAndInfoPlistOmitsLocalNetwork() throws {
        let model = try AppSource("Sources/Superdive/AppModel.swift")
        let start = try #require(model.body(of: "func start()"))
        #expect(!start.contains("session.prewarm()"))
        #expect(!start.contains(".prewarm()"))

        let plist = try String(contentsOf: DocsTests.root.appending(path: "Sources/Superdive/Info.plist"), encoding: .utf8)
        #expect(!plist.contains("NSLocalNetworkUsageDescription"))
    }
}
