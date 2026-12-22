import Foundation
import Synchronization
import Testing
import class SuperdiveCore.HiddenApps
import struct SuperdiveCore.HiddenApp
import protocol SuperdiveCore.HTTPTransport
import enum SuperdiveCore.PilotEvent
import class SuperdiveCore.T3CodeClient
@testable import SuperdiveMac

/// A T3 Code server that counts what it is asked.
private final class CountingServer: HTTPTransport {
    private let asked = Mutex<[String]>([])
    var paths: [String] { asked.withLock { $0 } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        asked.withLock { $0.append(url.path) }
        let body = #"{"projects":[{"id":"p","name":"Demo","workspaceRoot":"/tmp"}],"threads":[{"id":"t","projectId":"p","title":"Tests","status":"idle"}]}"#
        return (Data(body.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }
}

private struct NoSecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

/// Settings › T3 Code › Enable T3 Code control: off, nothing goes to the server, also while its pairing is kept.
@MainActor
@Suite struct AppT3CodeSwitchTests {
    @MainActor private final class Rig {
        let server = CountingServer()
        let settings: SettingsStore
        let controller: LiveSessionController
        var replies: [String] = []
        private var reading: Task<Void, Never>?
        private let suite = "superdive.tests.t3switch.\(UUID().uuidString)"

        init(enabled: Bool, token: String?) throws {
            settings = SettingsStore(defaults: try #require(UserDefaults(suiteName: suite)))
            settings.app.t3Code.enabled = enabled
            settings.app.t3Code.serverURL = "http://127.0.0.1:3773"
            settings.app.hiddenApps = [HiddenApp(bundleID: "org.whispersystems.signal-desktop", name: "Signal")]
            controller = LiveSessionController(
                settings: settings, keys: KeyStore(secrets: NoSecrets(), environment: [:], devFiles: []),
                warmUpServices: { _ in }, diagnostics: nil, t3CodeClient: T3CodeClient(http: server),
                t3CodeTokens: .inMemory(initialToken: token), hiddenApps: HiddenApps(), forgetSavedSteps: { _ in })
            let events = controller.events
            reading = Task { @MainActor [weak self] in
                for await event in events { if case .reply(let text) = event { self?.replies.append(text) } }
            }
        }

        func end() {
            controller.stop()
            reading?.cancel()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
    }

    private static let off = "T3 Code control is off. Turn it on in Settings → T3 Code."
    private static let notPaired = "T3 Code isn't connected yet. Pair it in Settings → T3 Code."

    @Test func offNothingIsSentAndTheCommandSaysWhereToTurnItOn() async throws {
        guard !ScreenLock.isLocked() else { try skipLive("the screen is locked, where no command runs") }
        let rig = try Rig(enabled: false, token: "bearer_test")
        defer { rig.end() }
        for (index, words) in ["list t3 threads", "tell t3 code to run the tests", "open t3 thread tests"].enumerated() {
            rig.controller.submit(words)
            #expect(await Starved.eventually { rig.replies.count == index + 1 && !rig.controller.hasTask }, "\(words)")
        }
        #expect(rig.replies == [Self.off, Self.off, Self.off])
        #expect(rig.server.paths.isEmpty)
        #expect(!rig.controller.t3CodeConnected)

        rig.settings.app.t3Code.enabled = true
        #expect(rig.controller.t3CodeConnected)
        rig.controller.submit("list t3 threads")
        #expect(await Starved.eventually { rig.replies.last?.contains("Tests") == true })
        #expect(!rig.server.paths.isEmpty)
    }

    /// While another task runs, the answer comes as a notice. This one is checked on a locked Mac too.
    @Test func offAlsoHoldsBesideARunningTask() async throws {
        for (enabled, token, answer) in [(false, "bearer_test", Self.off), (false, nil, Self.notPaired), (true, nil, Self.notPaired)] {
            let rig = try Rig(enabled: enabled, token: token)
            defer { rig.end() }
            // The question whether to show Signal again waits for its card.
            rig.controller.submit("stop hiding Signal")
            #expect(rig.controller.hasTask)
            for words in ["list t3 threads", "tell t3 code to run the tests"] {
                rig.controller.submit(words)
                #expect(rig.controller.notice == answer, "\(words)")
            }
            #expect(rig.server.paths.isEmpty)
            #expect(!rig.controller.t3CodeConnected)
            rig.settings.app.t3Code.enabled = true
            #expect(rig.controller.t3CodeConnected == (token != nil))
        }
    }

    /// The server above answers as T3 Code does, so that nothing asked of it is the switch's doing.
    @Test func theServerHereAnswers() async throws {
        let server = CountingServer()
        let list = try await T3CodeClient(http: server).snapshot(serverURL: try #require(URL(string: "http://127.0.0.1:3773")),
                                                                 bearerToken: "bearer_test")
        #expect(list.threads.map(\.title) == ["Tests"])
        #expect(!server.paths.isEmpty)
    }

    @Test func withoutAPairingItSaysToPair() async throws {
        guard !ScreenLock.isLocked() else { try skipLive("the screen is locked, where no command runs") }
        for enabled in [false, true] {
            let rig = try Rig(enabled: enabled, token: nil)
            defer { rig.end() }
            rig.controller.submit("list t3 threads")
            #expect(await Starved.eventually { rig.replies == [Self.notPaired] })
            #expect(!rig.controller.t3CodeConnected)
        }
    }

    /// The early connection while the user says "T3", and the phone's status, go by the same rule.
    @Test func everythingGoesThroughTheOneConnection() throws {
        let session = try AppSource("Sources/Superdive/Session/LiveSessionController.swift")
        let connection = try #require(session.body(of: "private func t3CodeConnection()"))
        #expect(AppSource.calls("guard t3Settings.enabled else { return nil }", before: ["t3CodeTokens.load()"], in: connection))
        #expect(session.text.components(separatedBy: "t3CodeTokens.load()").count == 2)
        #expect(session.text.contains("let connection = self.t3CodeConnection() {\n                self.prewarmedT3ThisUtterance = true"))
        #expect(try AppSource("Sources/Superdive/AppModel.swift").text
            .contains("t3CodeConnected: (session as? LiveSessionController)?.t3CodeConnected ?? false"))
        #expect(try AppSource("Sources/Superdive/Settings/T3CodeSettingsSection.swift").text
            .contains(".disabled(isBusy || !isPaired || !settings.enabled)"))
    }
}
