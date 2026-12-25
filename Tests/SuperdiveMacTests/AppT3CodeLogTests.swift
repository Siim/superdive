import Foundation
import Synchronization
import Testing
import struct SuperdiveCore.DiagnosticRecord
import enum SuperdiveCore.DiagnosticT3Command
import enum SuperdiveCore.DiagnosticT3Result
import protocol SuperdiveCore.DiagnosticSink
import class SuperdiveCore.HiddenApps
import struct SuperdiveCore.HiddenApp
import protocol SuperdiveCore.HTTPTransport
import class SuperdiveCore.T3CodeClient
@testable import SuperdiveMac

/// A T3 Code server with one project and one thread whose last reply is known. `failing` answers every request with an
/// error.
private final class ReplyingServer: HTTPTransport {
    static let threadTitle = "Nightly build"
    static let projectName = "Demo project"
    static let replyText = "All forty tests pass."

    private let failing: Bool
    init(failing: Bool = false) { self.failing = failing }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let (status, body): (Int, String)
        if failing {
            (status, body) = (500, #"{"error":"down"}"#)
        } else if url.path.hasSuffix("/bounded") {
            (status, body) = (200, """
            {"projection":{"messages":[{"role":"assistant","text":"\(Self.replyText)","createdAt":"2026-12-25T01:00:00Z","streaming":false}]}}
            """)
        } else {
            (status, body) = (200, """
            {"projects":[{"id":"p","name":"\(Self.projectName)","workspaceRoot":"/tmp"}],
             "threads":[{"id":"t","projectId":"p","title":"\(Self.threadTitle)","status":"idle"}]}
            """)
        }
        return (Data(body.utf8), try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
    }
}

private final class RecordingSink: DiagnosticSink {
    private let kept = Mutex<[DiagnosticRecord]>([])
    var t3Lines: [DiagnosticRecord] { kept.withLock { $0.filter { $0.kind == .t3Command } } }
    func record(_ record: DiagnosticRecord) { kept.withLock { $0.append(record) } }
    func flushSync() {}
}

private struct NoSecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

/// Each T3 Code voice command leaves one `t3_command` line in the diagnostic log: which kind, what it came to and how
/// long it took, as numbers and closed codes. The thread, the project, the reply and the words never reach it.
@MainActor
@Suite struct AppT3CodeLogTests {
    @MainActor private final class Rig {
        let sink = RecordingSink()
        let settings: SettingsStore
        let controller: LiveSessionController
        var replies: [String] = []
        private var reading: Task<Void, Never>?
        private let suite = "superdive.tests.t3log.\(UUID().uuidString)"

        init(server: ReplyingServer = ReplyingServer(), enabled: Bool = true, token: String? = "bearer_test") throws {
            settings = SettingsStore(defaults: try #require(MemoryDefaults(suiteName: suite)))
            settings.app.t3Code.enabled = enabled
            settings.app.t3Code.serverURL = "http://127.0.0.1:3773"
            settings.app.hiddenApps = [HiddenApp(bundleID: "org.whispersystems.signal-desktop", name: "Signal")]
            controller = LiveSessionController(
                settings: settings, keys: KeyStore(secrets: NoSecrets(), environment: [:], devFiles: []),
                warmUpServices: { _ in }, diagnostics: sink, t3CodeClient: T3CodeClient(http: server),
                t3CodeTokens: .inMemory(initialToken: token), hiddenApps: HiddenApps(), forgetSavedSteps: { _ in }, signals: .quiet)
            let events = controller.events
            reading = Task { @MainActor [weak self] in
                for await event in events { if case .reply(let text) = event { self?.replies.append(text) } }
            }
        }

        /// A task that waits for its card, so that what is said next runs beside it.
        func startWaitingTask() {
            controller.submit("stop hiding Signal")
        }

        func end() {
            controller.stop()
            reading?.cancel()
        }
    }

    private struct Line: Equatable {
        let command: DiagnosticT3Command?
        let result: DiagnosticT3Result?
        let alongside: Bool?
        let asksServer: Bool
        let callsAfterList: Bool

        init(_ command: DiagnosticT3Command, _ result: DiagnosticT3Result, alongside: Bool, asksServer: Bool, callsAfterList: Bool) {
            self.command = command
            self.result = result
            self.alongside = alongside
            self.asksServer = asksServer
            self.callsAfterList = callsAfterList
        }

        init(_ record: DiagnosticRecord) {
            command = record.t3Command
            result = record.t3Result
            alongside = record.alongside
            asksServer = record.t3ListMs != nil
            callsAfterList = record.t3CallMs != nil
        }
    }

    /// Every value is a number, a boolean or a closed code, and none of the names, the reply or the words is in it.
    private static func expectOnlyNumbersAndCodes(_ records: [DiagnosticRecord], said: [String]) throws {
        let allowed = DiagnosticRecord.allowedEnumValues
        for record in records {
            let json = try JSONEncoder().encode(record)
            let text = String(decoding: json, as: UTF8.self)
            for secret in [ReplyingServer.threadTitle, ReplyingServer.projectName, ReplyingServer.replyText] + said {
                #expect(!text.localizedCaseInsensitiveContains(secret), "\(secret) reached the log: \(text)")
            }
            let object = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
            for (key, value) in object {
                if let string = value as? String {
                    #expect(allowed.contains(string), "\(key) holds free text \(string)")
                } else {
                    #expect(value is NSNumber, "\(key) holds \(type(of: value))")
                }
            }
            #expect(record.durationMs.map { $0 >= 0 } == true)
            #expect(record.sessionKind == .appTyped)
        }
    }

    /// Beside a task: the reply comes as a notice, and the line says it ran alongside. Runs on a locked Mac too.
    @Test func besideATaskEachCommandLeavesOneLineOfNumbers() async throws {
        let rig = try Rig()
        defer { rig.end() }
        rig.startWaitingTask()
        #expect(rig.controller.hasTask)

        let said = ["list t3 threads", "what did t3 say", "what did t3 thread skyclone say"]
        for (index, words) in said.enumerated() {
            rig.controller.submit(words)
            #expect(await Starved.eventually { rig.sink.t3Lines.count == index + 1 }, "\(words)")
        }
        #expect(rig.controller.notice?.contains("Couldn't find a T3 Code thread") == true)

        let lines = rig.sink.t3Lines
        #expect(lines.map(Line.init) == [
            Line(.listThreads, .done, alongside: true, asksServer: true, callsAfterList: false),
            Line(.status, .done, alongside: true, asksServer: true, callsAfterList: true),
            Line(.status, .notFound, alongside: true, asksServer: true, callsAfterList: false),
        ])
        try Self.expectOnlyNumbersAndCodes(lines, said: ["skyclone"])
        #expect(rig.controller.hasTask, "the task beside it goes on")
    }

    /// A server that answers with an error, and a T3 Code that isn't paired or is switched off, each say so as a code.
    @Test func failuresAndAMissingPairingAreCodesToo() async throws {
        let failing = try Rig(server: ReplyingServer(failing: true))
        defer { failing.end() }
        failing.startWaitingTask()
        failing.controller.submit("what did t3 say")
        #expect(await Starved.eventually { failing.sink.t3Lines.count == 1 })
        #expect(failing.sink.t3Lines.map(Line.init) == [Line(.status, .failed, alongside: true, asksServer: true, callsAfterList: false)])

        for (enabled, token) in [(false, "bearer_test"), (true, nil)] {
            let off = try Rig(enabled: enabled, token: token)
            defer { off.end() }
            off.startWaitingTask()
            off.controller.submit("list t3 threads")
            #expect(off.sink.t3Lines.map(Line.init) == [Line(.listThreads, .notConnected, alongside: true, asksServer: false,
                                                             callsAfterList: false)])
            try Self.expectOnlyNumbersAndCodes(off.sink.t3Lines, said: [])
        }
        try Self.expectOnlyNumbersAndCodes(failing.sink.t3Lines, said: [])
    }

    /// With nothing else running the command is a task of its own; its line says so (`alongside` false).
    @Test func onItsOwnTheLineSaysWhatItCameTo() async throws {
        guard !ScreenLock.isLocked() else { try skipLive("the screen is locked, where no command runs") }
        let rig = try Rig()
        defer { rig.end() }
        let said = ["list t3 threads", "what did t3 say", "what did t3 thread skyclone say"]
        for (index, words) in said.enumerated() {
            rig.controller.submit(words)
            // The reply comes through the event stream, so it may arrive after the line is written.
            #expect(await Starved.eventually {
                rig.sink.t3Lines.count == index + 1 && rig.replies.count == index + 1 && !rig.controller.hasTask
            }, "\(words)")
        }
        #expect(rig.replies.count == 3)
        #expect(rig.replies.dropFirst().first?.contains(ReplyingServer.replyText) == true, "the reply is said, only not logged")
        #expect(rig.sink.t3Lines.map(Line.init) == [
            Line(.listThreads, .done, alongside: false, asksServer: true, callsAfterList: false),
            Line(.status, .done, alongside: false, asksServer: true, callsAfterList: true),
            Line(.status, .notFound, alongside: false, asksServer: true, callsAfterList: false),
        ])
        try Self.expectOnlyNumbersAndCodes(rig.sink.t3Lines, said: ["skyclone"])
    }

    /// A locked Mac runs no command on its own, and says so as `locked`.
    @Test func onALockedMacTheLineSaysLocked() async throws {
        guard ScreenLock.isLocked() else { try skipLive("the screen isn't locked") }
        let rig = try Rig()
        defer { rig.end() }
        rig.controller.submit("list t3 threads")
        #expect(await Starved.eventually { rig.sink.t3Lines.count == 1 })
        #expect(rig.sink.t3Lines.map(Line.init) == [Line(.listThreads, .locked, alongside: false, asksServer: false,
                                                         callsAfterList: false)])
    }
}
