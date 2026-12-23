import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveCar

// MARK: - Deterministic Test Doubles

private final class RecordingHTTPTransport: HTTPTransport {
    struct RecordedRequest: Sendable {
        var method: String
        var url: URL
        var headers: [String: String]
        var body: Data?
    }

    private let recorded = Mutex<[RecordedRequest]>([])
    private let handler: @Sendable (URLRequest) throws -> (Int, Data)

    init(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, Data)) {
        self.handler = handler
    }

    static func failing(label: String) -> RecordingHTTPTransport {
        RecordingHTTPTransport { request in
            throw SuperdiveError.refused("Unexpected \(label) HTTP request: \(request.url?.absoluteString ?? "nil")")
        }
    }

    var requests: [RecordedRequest] {
        recorded.withLock { $0 }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(string: "http://127.0.0.1")!
        recorded.withLock {
            $0.append(
                RecordedRequest(
                    method: request.httpMethod ?? "GET",
                    url: url,
                    headers: request.allHTTPHeaderFields ?? [:],
                    body: request.httpBody
                )
            )
        }
        let (status, data) = try handler(request)
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, response)
    }
}

private final class RecordingT3WebSocketConnection: T3CodeWebSocketConnection {
    private struct State: Sendable {
        var sentFrames: [String] = []
        var incomingQueue: [String] = []
        var closed: Bool = false
    }

    private let state = Mutex<State>(State())
    private let responder: @Sendable (String) throws -> [String]

    init(responder: @escaping @Sendable (String) throws -> [String]) {
        self.responder = responder
    }

    var sentFrames: [String] { state.withLock { $0.sentFrames } }
    var isClosed: Bool { state.withLock { $0.closed } }

    func send(_ text: String) async throws {
        let replies = try responder(text)
        state.withLock {
            $0.sentFrames.append(text)
            $0.incomingQueue.append(contentsOf: replies)
        }
    }

    func receive() async throws -> String {
        let next: String? = state.withLock { s in
            guard !s.incomingQueue.isEmpty else { return nil }
            return s.incomingQueue.removeFirst()
        }
        guard let next else {
            throw URLError(.networkConnectionLost)
        }
        return next
    }

    func close() async {
        state.withLock { $0.closed = true }
    }
}

private final class RecordingT3WebSocketTransport: T3CodeWebSocketTransport {
    struct Attempt: Sendable {
        var url: URL
        var headers: [String: String]
        var connection: RecordingT3WebSocketConnection
    }

    private let state = Mutex<[Attempt]>([])
    private let responder: @Sendable (URL, [String: String], String) throws -> [String]

    init(responder: @escaping @Sendable (URL, [String: String], String) throws -> [String]) {
        self.responder = responder
    }

    static func failing() -> RecordingT3WebSocketTransport {
        RecordingT3WebSocketTransport { url, _, _ in
            throw SuperdiveError.refused("Unexpected T3 WebSocket connection: \(url.absoluteString)")
        }
    }

    var attempts: [Attempt] { state.withLock { $0 } }

    var allSentFrames: [String] {
        state.withLock { $0.flatMap { $0.connection.sentFrames } }
    }

    func connect(url: URL, headers: [String: String]) async throws -> any T3CodeWebSocketConnection {
        let responder = self.responder
        let connection = RecordingT3WebSocketConnection { frame in
            try responder(url, headers, frame)
        }
        state.withLock {
            $0.append(Attempt(url: url, headers: headers, connection: connection))
        }
        return connection
    }
}

// MARK: - JSON & Fixture Helpers

private func encodeISO8601JSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return try encoder.encode(value)
}

private func decodeISO8601JSON<T: Decodable>(_ type: T.Type, from data: Data?) throws -> T {
    let raw = try #require(data)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(type, from: raw)
}

private func parseJSONObject(_ string: String) throws -> [String: Any] {
    try parseJSONObject(Data(string.utf8))
}

private func parseJSONObject(_ data: Data?) throws -> [String: Any] {
    let raw = try #require(data)
    return try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
}

@MainActor
private func makeIsolatedSettings() -> (settings: CarSettingsStore, suiteName: String) {
    let suiteName = "com.haugas.superdive.car.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    return (CarSettingsStore(defaults: defaults), suiteName)
}

private func removeIsolatedDefaults(suiteName: String) {
    UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
}

// MARK: - CarAppController Unit Tests

@Suite("SuperdiveCar Controller")
@MainActor
struct SuperdiveCarTests {
    // MARK: 1. Local Voice Toggle Commands (English & Estonian, zero network)

    @Test func voiceToggleCommandsUpdateSettingsLocallyWithoutNetwork() async {
        let (settings, suiteName) = makeIsolatedSettings()
        defer { removeIsolatedDefaults(suiteName: suiteName) }

        let t3HTTP = RecordingHTTPTransport.failing(label: "T3")
        let t3WS = RecordingT3WebSocketTransport.failing()
        let macHTTP = RecordingHTTPTransport.failing(label: "Mac")

        // Leave `.elevenLabs` absent so spoken-reply synthesis stays silent and headless in tests.
        let keychain = CarKeychainStore.inMemory()
        let controller = CarAppController(
            settings: settings,
            keychain: keychain,
            t3Client: T3CodeClient(http: t3HTTP, webSocket: t3WS),
            remoteClient: RemoteRelayClient(transport: macHTTP)
        )

        #expect(controller.settings.voiceReply.enabled == true)

        let offReply = await controller.submitCommand("turn off voice", source: "carplay")
        #expect(controller.settings.voiceReply.enabled == false)
        #expect(offReply == "Voice replies off.")
        #expect(controller.subtitleText == "Voice replies off.")
        #expect(controller.history.first?.targetLabel == "Voice")

        let onReply = await controller.submitCommand("hääl sisse", source: "carplay")
        #expect(controller.settings.voiceReply.enabled == true)
        #expect(onReply == "Häälvastused sees.")
        #expect(controller.subtitleText == "Häälvastused sees.")
        #expect(controller.history.first?.targetLabel == "Voice")

        let muteReply = await controller.submitCommand("be quiet", source: "carplay")
        #expect(controller.settings.voiceReply.enabled == true)
        #expect(muteReply == "Muted.")

        #expect(t3HTTP.requests.isEmpty)
        #expect(t3WS.attempts.isEmpty)
        #expect(macHTTP.requests.isEmpty)
    }

    // MARK: 2. Local Subtitle Restyle Commands (English & Estonian + WCAG AA guard)

    @Test func subtitleRestyleCommandsUpdateTextStyleWithoutNetwork() async {
        let (settings, suiteName) = makeIsolatedSettings()
        defer { removeIsolatedDefaults(suiteName: suiteName) }

        let t3HTTP = RecordingHTTPTransport.failing(label: "T3")
        let t3WS = RecordingT3WebSocketTransport.failing()
        let macHTTP = RecordingHTTPTransport.failing(label: "Mac")

        let controller = CarAppController(
            settings: settings,
            keychain: CarKeychainStore.inMemory(),
            t3Client: T3CodeClient(http: t3HTTP, webSocket: t3WS),
            remoteClient: RemoteRelayClient(transport: macHTTP)
        )

        let colorReply = await controller.submitCommand("yellow subtitles on black", source: "ios")
        #expect(controller.settings.textStyle.textColor == .yellow)
        #expect(controller.settings.textStyle.backgroundColor == .black)
        #expect(colorReply.lowercased().contains("yellow"))
        #expect(colorReply.lowercased().contains("black"))
        #expect(controller.history.first?.targetLabel == "Display")

        let expectedBiggerSize = OnScreenTextStyle.defaultStepBaseFontSize + OnScreenTextStyle.fontSizeStep
        let sizeReply = await controller.submitCommand("suuremad subtiitrid", source: "ios")
        #expect(controller.settings.textStyle.fontSize == expectedBiggerSize)
        #expect(controller.settings.textStyle.textColor == .yellow)
        #expect(controller.settings.textStyle.backgroundColor == .black)
        #expect(controller.settings.textStyle.subtitleFontSize > OnScreenTextStyle.defaultSubtitleFontSize)
        #expect(!sizeReply.isEmpty)

        // Low-contrast color pair must be rejected without mutating the current readable style.
        let rejectedReply = await controller.submitCommand("white subtitles on yellow", source: "ios")
        #expect(rejectedReply.lowercased().contains("contrast"))
        #expect(controller.settings.textStyle.textColor == .yellow)
        #expect(controller.settings.textStyle.backgroundColor == .black)

        #expect(t3HTTP.requests.isEmpty)
        #expect(t3WS.attempts.isEmpty)
        #expect(macHTTP.requests.isEmpty)
    }

    // MARK: 3. Direct T3 Code Pairing & Voice Command Routing

    @Test func directT3CodePairingListThreadsAndSendPromptRouting() async throws {
        let (settings, suiteName) = makeIsolatedSettings()
        defer { removeIsolatedDefaults(suiteName: suiteName) }

        let t3HTTP = RecordingHTTPTransport { request in
            switch request.url?.path {
            case "/oauth/token":
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
                let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
                #expect(body.contains("subject_token=t3_pair_code_12345"))
                return (200, Data(#"{"access_token":"t3_durable_bearer_999","token_type":"Bearer","expires_in":3600,"scope":"orchestration:read orchestration:operate"}"#.utf8))
            case "/api/orchestration/shell":
                #expect(request.httpMethod == "GET")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer t3_durable_bearer_999")
                #expect(request.value(forHTTPHeaderField: "x-t3-orchestration-protocol") == "2")
                let shellJSON = """
                {
                  "projects": [
                    { "id": "proj-1", "title": "Superdive", "workspaceRoot": "/Users/dev/skyclone" }
                  ],
                  "threads": [
                    {
                      "id": "thr-oldest",
                      "projectId": "proj-1",
                      "title": "Refactor audio pipeline",
                      "status": "idle",
                      "updatedAt": "2026-12-16T10:00:00Z"
                    },
                    {
                      "id": "thr-latest",
                      "projectId": "proj-1",
                      "title": "CarPlay companion",
                      "status": "running",
                      "updatedAt": "2026-12-16T12:00:00Z",
                      "latestVisibleMessage": { "id": "m1", "role": "assistant", "text": "Building CarPlay scene" }
                    }
                  ]
                }
                """
                return (200, Data(shellJSON.utf8))
            case "/api/auth/websocket-ticket/rpc":
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer t3_durable_bearer_999")
                return (200, Data(#"{"ticket":"ws_ticket_car_01"}"#.utf8))
            case "/api/orchestration/threads/thr-latest/bounded":
                return (200, Data(#"{"projection":{"messages":[{"role":"assistant","text":"The dashboard is built.","createdAt":"2026-12-16T12:00:00Z"}]}}"#.utf8))
            default:
                return (404, Data(#"{"error":"unexpected path"}"#.utf8))
            }
        }

        let dispatchedMessages = Mutex<[(threadID: String, text: String)]>([])

        let t3WS = RecordingT3WebSocketTransport { _, headers, frame in
            #expect(headers["Authorization"] == "Bearer t3_durable_bearer_999")
            let request = try parseJSONObject(frame)
            let reqID = try #require(request["id"] as? String)
            let tag = try #require(request["tag"] as? String)

            switch tag {
            case "orchestration.dispatchCommand":
                let payload = try #require(request["payload"] as? [String: Any])
                #expect(payload["type"] as? String == "message.dispatch")
                let threadID = try #require(payload["threadId"] as? String)
                let text = try #require(payload["text"] as? String)
                dispatchedMessages.withLock { $0.append((threadID: threadID, text: text)) }

                let okFrame = """
                {
                  "_tag": "Exit",
                  "requestId": "\(reqID)",
                  "exit": {
                    "_tag": "Success",
                    "value": { "sequence": 1 }
                  }
                }
                """
                return [okFrame]

            default:
                throw SuperdiveError.invalidOutput("Unexpected RPC tag: \(tag)")
            }
        }

        let macHTTP = RecordingHTTPTransport.failing(label: "Mac")
        let keychain = CarKeychainStore.inMemory()
        let controller = CarAppController(
            settings: settings,
            keychain: keychain,
            t3Client: T3CodeClient(http: t3HTTP, webSocket: t3WS),
            remoteClient: RemoteRelayClient(transport: macHTTP)
        )

        let pairResult = await controller.pairT3Code(
            raw: "http://100.64.0.15:3773/pair#token=t3_pair_code_12345&label=Studio%20T3"
        )
        let pairedSnapshot = try pairResult.get()
        #expect(pairedSnapshot.threads.count == 2)
        #expect(controller.isT3Paired == true)
        #expect(controller.t3Connected == true)
        #expect(controller.t3Error == nil)
        #expect(controller.settings.t3Code.serverURL == "http://100.64.0.15:3773")
        #expect(controller.settings.t3Code.label == "Studio T3")
        #expect(controller.keychain.load(.t3Code) == "t3_durable_bearer_999")

        let listReply = await controller.submitCommand("list t3 threads", source: "carplay")
        #expect(listReply.contains("2 T3 Code threads:"))
        #expect(listReply.contains("CarPlay companion (running)"))
        #expect(listReply.contains("Refactor audio pipeline"))
        #expect(controller.history.first?.targetLabel == "T3 Code")

        let sendReply = await controller.submitCommand("tell t3 code fix tests", source: "carplay")
        #expect(sendReply == "Sent to CarPlay companion.")
        let sent = dispatchedMessages.withLock { $0 }
        #expect(sent.count == 1)
        #expect(sent.first?.threadID == "thr-latest")
        #expect(sent.first?.text == "fix tests")

        let status = await controller.submitCommand("what did t3 say?", source: "carplay")
        #expect(status.contains("CarPlay companion"))
        #expect(status.contains("The dashboard is built."))
        #expect(macHTTP.requests.isEmpty)
    }

    // MARK: 4. Direct Mac Remote Pairing, Status Refresh, Command Routing & Pending Review Control

    @Test func directMacRemotePairingStatusCommandAndReviewApproveDecline() async throws {
        let (settings, suiteName) = makeIsolatedSettings()
        defer { removeIsolatedDefaults(suiteName: suiteName) }

        let statusQueue = Mutex<[RemoteMacStatus]>([
            // 1. Initial status fetched right after pairing
            RemoteMacStatus(
                machineName: "Siim's MacBook Pro",
                state: "idle",
                frontmostApp: "Xcode",
                t3CodeConnected: true
            ),
            // 2. Explicit refreshMacStatus()
            RemoteMacStatus(
                machineName: "Siim's MacBook Pro",
                state: "idle",
                frontmostApp: "Safari",
                lastReply: "Ready",
                t3CodeConnected: true
            ),
            // 3. Status with pending review #1 (to be approved)
            RemoteMacStatus(
                machineName: "Siim's MacBook Pro",
                state: "review",
                frontmostApp: "Mail",
                activeRequest: "Send email to Alex",
                pendingReview: RemotePendingReview(
                    id: "a-1",
                    summary: "Send email to Alex",
                    app: "Mail",
                    warning: "External recipient",
                    isExplicit: true
                ),
                t3CodeConnected: true
            ),
            // 4. Status with pending review #2 (to be declined)
            RemoteMacStatus(
                machineName: "Siim's MacBook Pro",
                state: "review",
                frontmostApp: "Finder",
                activeRequest: "Delete build cache",
                pendingReview: RemotePendingReview(
                    id: "a-2",
                    summary: "Delete 3 files",
                    app: "Finder",
                    isExplicit: true
                ),
                t3CodeConnected: true
            ),
        ])

        let recordedCommands = Mutex<[RemoteCommandRequest]>([])
        let recordedControls = Mutex<[RemoteControlRequest]>([])

        let macHTTP = RecordingHTTPTransport { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/api/pair"):
                let pairReq = try decodeISO8601JSON(RemotePairRequest.self, from: request.httpBody)
                #expect(pairReq.token == "mac_pair_tok_88")
                let body = try encodeISO8601JSON(
                    RemotePairResponse(bearerToken: "mac_bearer_secret_77", machineName: "Siim's MacBook Pro")
                )
                return (200, body)

            case ("GET", "/api/status"):
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer mac_bearer_secret_77")
                let nextStatus = statusQueue.withLock { queue -> RemoteMacStatus in
                    if queue.count > 1 {
                        return queue.removeFirst()
                    }
                    return queue.first ?? RemoteMacStatus(machineName: "Siim's MacBook Pro", state: "idle")
                }
                return (200, try encodeISO8601JSON(nextStatus))

            case ("POST", "/api/command"):
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer mac_bearer_secret_77")
                let cmdReq = try decodeISO8601JSON(RemoteCommandRequest.self, from: request.httpBody)
                recordedCommands.withLock { $0.append(cmdReq) }
                let updated = RemoteMacStatus(
                    machineName: "Siim's MacBook Pro",
                    state: "done",
                    frontmostApp: "Safari",
                    lastReply: "Opened Safari.",
                    t3CodeConnected: true
                )
                let response = RemoteCommandResponse(accepted: true, reply: "Opened Safari.", status: updated)
                return (200, try encodeISO8601JSON(response))

            case ("POST", "/api/control"):
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer mac_bearer_secret_77")
                let ctrlReq = try decodeISO8601JSON(RemoteControlRequest.self, from: request.httpBody)
                recordedControls.withLock { $0.append(ctrlReq) }
                let nextState = ctrlReq.action == .approve ? "running" : "idle"
                let cleared = RemoteMacStatus(
                    machineName: "Siim's MacBook Pro",
                    state: nextState,
                    frontmostApp: "Mail",
                    pendingReview: nil,
                    t3CodeConnected: true
                )
                return (200, try encodeISO8601JSON(cleared))

            default:
                return (404, Data(#"{"error":"unexpected endpoint"}"#.utf8))
            }
        }

        let t3HTTP = RecordingHTTPTransport.failing(label: "T3")
        let t3WS = RecordingT3WebSocketTransport.failing()
        let keychain = CarKeychainStore.inMemory()
        let controller = CarAppController(
            settings: settings,
            keychain: keychain,
            t3Client: T3CodeClient(http: t3HTTP, webSocket: t3WS),
            remoteClient: RemoteRelayClient(transport: macHTTP)
        )

        // Pair Mac Remote
        let pairResult = await controller.pairMacRemote(
            raw: "superdive://pair?url=http%3A%2F%2F100.64.0.10%3A3842&token=mac_pair_tok_88"
        )
        let initialStatus = try pairResult.get()
        #expect(initialStatus.machineName == "Siim's MacBook Pro")
        #expect(controller.isMacPaired == true)
        #expect(controller.macConnected == true)
        #expect(controller.macError == nil)
        #expect(controller.settings.macRemote.serverURL == "http://100.64.0.10:3842")
        #expect(controller.keychain.load(.macRemote) == "mac_bearer_secret_77")

        // Refresh Mac status
        await controller.refreshMacStatus()
        #expect(controller.macStatus?.frontmostApp == "Safari")
        #expect(controller.macConnected == true)

        // Route "open Safari" to Mac
        let openReply = await controller.submitCommand("open Safari", source: "carplay")
        #expect(openReply == "Opened Safari.")
        #expect(controller.history.first?.targetLabel == "Mac")
        let sentCommands = recordedCommands.withLock { $0 }
        #expect(sentCommands.count == 1)
        #expect(sentCommands.first?.text == "open Safari")
        #expect(sentCommands.first?.target == .auto)
        #expect(sentCommands.first?.source == "carplay")

        // Pending review -> verbal "approve"
        await controller.refreshMacStatus()
        #expect(controller.macStatus?.pendingReview?.summary == "Send email to Alex")

        let approveReply = await controller.submitCommand("approve", source: "carplay")
        #expect(approveReply == "Approved Mac review.")
        #expect(controller.macStatus?.pendingReview == nil)
        #expect(controller.history.first?.targetLabel == "Mac Review")

        // Pending review -> verbal "decline"
        await controller.refreshMacStatus()
        #expect(controller.macStatus?.pendingReview?.summary == "Delete 3 files")

        let declineReply = await controller.submitCommand("decline", source: "carplay")
        #expect(declineReply == "Declined Mac review.")
        #expect(controller.macStatus?.pendingReview == nil)
        #expect(controller.history.first?.targetLabel == "Mac Review")

        // Each answer names the card that was on the phone.
        #expect(recordedControls.withLock { $0 } == [
            RemoteControlRequest(action: .approve, review: "a-1", spoken: true),
            RemoteControlRequest(action: .decline, review: "a-2", spoken: true),
        ])
        #expect(t3HTTP.requests.isEmpty)
        #expect(t3WS.attempts.isEmpty)
    }

    /// A Mac that says no is still there: the phone says it in the Mac's words, stays connected and shows what waits now.
    @Test(arguments: [true, false]) func aRefusedAnswerKeepsTheConnectionAndShowsTheCardThatWaitsNow(aloud: Bool) async throws {
        let no = "Another review card is waiting on your Mac now."
        let shown = RemotePendingReview(id: "a-1", summary: "Send email to Alex")
        let waiting = Mutex(shown)
        let answers = Mutex<[RemoteControlRequest]>([])
        let http = RecordingHTTPTransport { request in
            switch request.url?.path {
            case "/api/pair":
                return (200, try encodeISO8601JSON(RemotePairResponse(bearerToken: "secret", machineName: "Mac")))
            case "/api/status":
                return (200, try encodeISO8601JSON(RemoteMacStatus(machineName: "Mac", state: "review", pendingReview: waiting.withLock { $0 })))
            case "/api/control":
                let answer = try decodeISO8601JSON(RemoteControlRequest.self, from: request.httpBody)
                answers.withLock { $0.append(answer) }
                return (409, try encodeISO8601JSON(["error": no]))
            default:
                return (404, Data())
            }
        }
        let (settings, suiteName) = makeIsolatedSettings()
        defer { removeIsolatedDefaults(suiteName: suiteName) }
        let controller = CarAppController(
            settings: settings, keychain: .inMemory(),
            t3Client: T3CodeClient(http: RecordingHTTPTransport.failing(label: "T3"), webSocket: RecordingT3WebSocketTransport.failing()),
            remoteClient: RemoteRelayClient(transport: http)
        )
        _ = try await controller.pairMacRemote(raw: "superdive://pair?url=http%3A%2F%2F100.64.0.10%3A3842&token=tok").get()
        await controller.refreshMacStatus()
        #expect(controller.macStatus?.pendingReview == shown)

        // The Mac has gone on to another card, and the phone hasn't looked since.
        waiting.withLock { $0 = RemotePendingReview(id: "a-2", summary: "Delete 3 files") }
        let said: String
        if aloud {
            said = await controller.submitCommand("approve", source: "carplay")
        } else {
            await controller.sendMacControl(.approve, review: shown)
            said = controller.subtitleText
        }
        #expect(said.contains(no))
        // The Mac hears which it was: a tap may approve more than words.
        #expect(answers.withLock { $0 } == [RemoteControlRequest(action: .approve, review: "a-1", spoken: aloud ? true : nil)])
        #expect(controller.macConnected)
        #expect(controller.macStatus?.pendingReview?.id == "a-2")
    }

    // MARK: 4b. Words for a thread, and words for the Mac's card

    /// A phone paired with a Mac on which a card waits and with a T3 Code that works on one of its two threads.
    @MainActor
    private final class PairedRig {
        let controller: CarAppController
        private let suiteName: String
        private let sent = Shared<[String]>([])
        private let answers = Shared<[RemoteControlRequest]>([])
        private let commands = Shared<[String]>([])

        private final class Shared<Value: Sendable>: Sendable {
            private let value: Mutex<Value>
            init(_ value: Value) { self.value = Mutex(value) }
            func get() -> Value { value.withLock { $0 } }
            func change(_ body: (inout Value) -> Void) { value.withLock { body(&$0) } }
        }

        /// "thread: words", "new: words" and "stop: thread".
        var threads: [String] { sent.get() }
        var macAnswers: [RemoteControlRequest] { answers.get() }
        var macCommands: [String] { commands.get() }

        init(review: RemotePendingReview? = RemotePendingReview(id: "a-1", summary: "Delete 3 files", app: "Finder")) async throws {
            let (settings, suiteName) = makeIsolatedSettings()
            self.suiteName = suiteName
            let sent = sent, answers = answers, commands = commands
            let mac = RecordingHTTPTransport { request in
                let status = RemoteMacStatus(machineName: "Mac", state: "confirming", activeRequest: "clean up", pendingReview: review)
                switch request.url?.path {
                case "/api/pair": return (200, try encodeISO8601JSON(RemotePairResponse(bearerToken: "m", machineName: "Mac")))
                case "/api/status": return (200, try encodeISO8601JSON(status))
                case "/api/command":
                    let command = try decodeISO8601JSON(RemoteCommandRequest.self, from: request.httpBody)
                    commands.change { $0.append(command.text) }
                    return (200, try encodeISO8601JSON(RemoteCommandResponse(accepted: true, reply: "Sent.", status: status)))
                case "/api/control":
                    let answer = try decodeISO8601JSON(RemoteControlRequest.self, from: request.httpBody)
                    answers.change { $0.append(answer) }
                    return (200, try encodeISO8601JSON(status))
                default: return (404, Data("{}".utf8))
                }
            }
            let t3 = RecordingHTTPTransport { request in
                switch request.url?.path {
                case "/oauth/token": return (200, Data(#"{"access_token":"t","token_type":"Bearer","expires_in":3600,"scope":"orchestration:read orchestration:operate"}"#.utf8))
                case "/api/orchestration/shell": return (200, Data("""
                    {"projects": [{"id": "p", "title": "Superdive", "workspaceRoot": "/dev"}], "threads": [
                      {"id": "idle", "projectId": "p", "title": "Migration", "status": "idle", "updatedAt": "2026-12-16T10:00:00Z"},
                      {"id": "busy", "projectId": "p", "title": "Audio", "status": "running", "updatedAt": "2026-12-16T12:00:00Z"}]}
                    """.utf8))
                case "/api/auth/websocket-ticket/rpc": return (200, Data(#"{"ticket":"w"}"#.utf8))
                default: return (404, Data("{}".utf8))
                }
            }
            let socket = RecordingT3WebSocketTransport { _, _, frame in
                let request = try parseJSONObject(frame)
                let id = try #require(request["id"] as? String)
                let payload = request["payload"] as? [String: Any] ?? [:]
                let text = payload["text"] as? String ?? (payload["message"] as? [String: Any])?["text"] as? String
                let thread = payload["threadId"] as? String ?? "?"
                sent.change {
                    if (payload["type"] as? String)?.contains("stop") == true {
                        $0.append("stop: \(thread)")
                    } else if let text {
                        $0.append("\(["idle", "busy"].contains(thread) ? thread : "new"): \(text)")
                    }
                }
                return [#"{"_tag":"Exit","requestId":"\#(id)","exit":{"_tag":"Success","value":{"sequence":1}}}"#]
            }
            controller = CarAppController(
                settings: settings, keychain: .inMemory(), t3Client: T3CodeClient(http: t3, webSocket: socket),
                remoteClient: RemoteRelayClient(transport: mac)
            )
            _ = try await controller.pairMacRemote(raw: "superdive://pair?url=http%3A%2F%2F100.64.0.10%3A3842&token=tok").get()
            _ = try await controller.pairT3Code(raw: "http://100.64.0.15:3773/pair#token=t3_pair_code_12345").get()
            #expect(controller.macStatus?.pendingReview == review && controller.t3Snapshot.threads.count == 2)
        }

        func end() { removeIsolatedDefaults(suiteName: suiteName) }
    }

    /// Everything that would answer the card, or control the Mac or the phone, if it weren't said to a thread.
    nonisolated static let answersToAThread = [
        "yes", "go ahead", "proceed", "approve", "jah", "sobib", "kinnita", "no", "cancel", "don't", "ei", "decline", "pause", "continue",
        "mute", "make the text bigger",
    ]

    @Test(arguments: answersToAThread) func wordsForAThreadGoToThatThread(words: String) async throws {
        let rig = try await PairedRig()
        defer { rig.end() }
        await rig.controller.submitCommand(words, targetThreadID: "idle", forceTarget: .t3Code, source: "thread_sheet")
        #expect(rig.threads == ["idle: \(words)"])
        // The Siri intent, which names no thread when none is there yet.
        await rig.controller.submitCommand(words, forceTarget: .t3Code, source: "siri")
        // "Cancel" is "stop", which a thread at work takes as that.
        #expect(rig.threads.count == 2 && rig.threads.last == (words == "cancel" ? "stop: busy" : "busy: \(words)"))
        #expect(rig.macAnswers.isEmpty && rig.macCommands.isEmpty)
        #expect(rig.controller.macStatus?.pendingReview?.id == "a-1", "the card still waits")
    }

    /// A command that names no thread is for the one it was said to, not for the default or the busiest one.
    @Test func aCommandToAThreadIsForThatThread() async throws {
        let rig = try await PairedRig()
        defer { rig.end() }
        await rig.controller.submitCommand("Tell T3 Code to run the tests", targetThreadID: "idle", forceTarget: .t3Code)
        await rig.controller.submitCommand("Stop T3 Code", targetThreadID: "idle", forceTarget: .t3Code)
        #expect(rig.threads == ["idle: run the tests", "stop: idle"])
        // One that names a thread goes there, from wherever it is said.
        await rig.controller.submitCommand("Stop T3 thread Audio", targetThreadID: "idle", forceTarget: .t3Code)
        #expect(rig.threads.last == "stop: busy")
        #expect(rig.macAnswers.isEmpty && rig.macCommands.isEmpty)
    }

    /// "Stop" to a thread stops that one, not the Mac's task nor another thread.
    @Test func stopToAThreadStopsThatThread() async throws {
        let rig = try await PairedRig()
        defer { rig.end() }
        await rig.controller.submitCommand("stop", targetThreadID: "busy", forceTarget: .t3Code, source: "thread_sheet")
        #expect(rig.threads == ["stop: busy"])
        await rig.controller.submitCommand("stop", targetThreadID: "idle", forceTarget: .t3Code, source: "thread_sheet")
        #expect(rig.threads == ["stop: busy", "idle: stop"])
        #expect(rig.macAnswers.isEmpty)
    }

    /// With T3 Code as the usual target, "yes" and "no" are for the thread, and only words about a card are for the card.
    @Test func withT3CodeAsTheTargetOnlyTheCardsOwnWordsAnswerIt() async throws {
        let rig = try await PairedRig()
        defer { rig.end() }
        rig.controller.settings.routingMode = .t3Code
        for words in ["yes", "no", "jah", "ei"] { await rig.controller.submitCommand(words) }
        #expect(rig.threads.count == 4 && rig.macAnswers.isEmpty)
        await rig.controller.submitCommand("Approve.")
        await rig.controller.submitCommand("don't approve")
        #expect(rig.threads.count == 4)
        #expect(rig.macAnswers.map(\.action) == [.approve, .decline])
    }

    @Test(arguments: [("approve", RemoteControlAction.approve), ("Superdive, approve it please", .approve), ("Kinnita.", .approve),
                      ("Yes, approve it.", .approve), ("approve this one", .approve), ("Jah, kinnita see ära!", .approve),
                      ("not now", .decline), ("No, don't.", .decline), ("ei, aitäh", .decline), ("mitte praegu", .decline),
                      ("palun kinnita", .approve), ("no", .decline), ("don't approve", .decline), ("ära kinnita", .decline), ("Ei!", .decline)])
    func wordsWithNoTargetAnswerTheCard(words: String, action: RemoteControlAction) async throws {
        let rig = try await PairedRig()
        defer { rig.end() }
        await rig.controller.submitCommand(words, source: "carplay")
        #expect(rig.macAnswers == [RemoteControlRequest(action: action, review: "a-1", spoken: true)])
        #expect(rig.macCommands.isEmpty && rig.threads.isEmpty)
    }

    /// A yes that isn't "approve" does nothing, on the Mac or anywhere, and the phone says what does.
    @Test(arguments: ["yes", "Go ahead.", "ok", "allow", "proceed", "confirm", "approve?", "jah", "luba", "nõus", "sobib", "kiida heaks"])
    func yesApprovesNothing(words: String) async throws {
        let rig = try await PairedRig()
        defer { rig.end() }
        let reply = await rig.controller.submitCommand(words, source: "carplay")
        #expect(reply.contains("approve") || reply.contains("kinnita"))
        #expect(rig.macAnswers.isEmpty && rig.macCommands.isEmpty && rig.threads.isEmpty)
    }

    /// With no card, they are words like any others.
    @Test func withNoCardYesIsARequest() async throws {
        let rig = try await PairedRig(review: nil)
        defer { rig.end() }
        await rig.controller.submitCommand("yes")
        #expect(rig.macCommands == ["yes"] && rig.macAnswers.isEmpty)
    }

    // MARK: 5. Deep Link Handling (`superdive://pair?...` and `t3code://pair?...`)

    @Test func deepLinksPairMacRemoteAndT3CodeAndIgnoreUnknownSchemes() async throws {
        let (settings, suiteName) = makeIsolatedSettings()
        defer { removeIsolatedDefaults(suiteName: suiteName) }

        let macHTTP = RecordingHTTPTransport { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/api/pair"):
                let pairReq = try decodeISO8601JSON(RemotePairRequest.self, from: request.httpBody)
                #expect(pairReq.token == "deep_mac_pair_111")
                return (200, try encodeISO8601JSON(
                    RemotePairResponse(bearerToken: "deep_mac_bearer_222", machineName: "Work Mac Studio")
                ))
            case ("GET", "/api/status"):
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer deep_mac_bearer_222")
                return (200, try encodeISO8601JSON(
                    RemoteMacStatus(machineName: "Work Mac Studio", state: "idle", frontmostApp: "Terminal")
                ))
            default:
                return (404, Data("{}".utf8))
            }
        }

        let t3HTTP = RecordingHTTPTransport { request in
            switch request.url?.path {
            case "/api/auth/bootstrap/bearer":
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer deep_t3_pair_333")
                return (200, Data(#"{"token":"deep_t3_bearer_444"}"#.utf8))
            case "/api/auth/websocket-ticket/rpc":
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer deep_t3_bearer_444")
                return (200, Data(#"{"ticket":"deep_ws_ticket_555"}"#.utf8))
            default:
                return (404, Data("{}".utf8))
            }
        }

        let t3WS = RecordingT3WebSocketTransport { _, headers, frame in
            #expect(headers["Authorization"] == "Bearer deep_t3_bearer_444")
            let request = try parseJSONObject(frame)
            let reqID = try #require(request["id"] as? String)
            let snapshotFrame = """
            {
              "_tag": "Exit",
              "requestId": "\(reqID)",
              "exit": {
                "_tag": "Success",
                "value": {
                  "projects": [
                    { "id": "p-deep", "title": "Superdive", "cwd": "/Users/dev/skyclone" }
                  ],
                  "threads": [
                    {
                      "id": "t-deep-1",
                      "projectId": "p-deep",
                      "title": "Deep link test thread",
                      "workState": "idle",
                      "updatedAt": "2026-12-16T14:00:00Z"
                    }
                  ]
                }
              }
            }
            """
            return [snapshotFrame]
        }

        let keychain = CarKeychainStore.inMemory()
        let controller = CarAppController(
            settings: settings,
            keychain: keychain,
            t3Client: T3CodeClient(http: t3HTTP, webSocket: t3WS),
            remoteClient: RemoteRelayClient(transport: macHTTP)
        )

        // 1. Unknown scheme returns nil without touching network
        let ignored = await controller.handleDeepLink(try #require(URL(string: "https://example.com/pair")))
        #expect(ignored == nil)
        #expect(macHTTP.requests.isEmpty)
        #expect(t3HTTP.requests.isEmpty)

        // 2. `superdive://pair?...` deep link pairs Mac Remote
        let macDeepLink = try #require(
            URL(string: "superdive://pair?url=http%3A%2F%2F100.64.0.22%3A3842&token=deep_mac_pair_111&label=Work%20Mac%20Studio")
        )
        let macOutcome = await controller.handleDeepLink(macDeepLink)
        #expect(macOutcome == "Paired with Work Mac Studio.")
        #expect(controller.isMacPaired == true)
        #expect(controller.macConnected == true)
        #expect(controller.settings.macRemote.serverURL == "http://100.64.0.22:3842")
        #expect(controller.keychain.load(.macRemote) == "deep_mac_bearer_222")

        // 3. `t3code://pair?...` deep link pairs T3 Code directly
        let t3DeepLink = try #require(
            URL(string: "t3code://pair?url=http%3A%2F%2F100.64.0.22%3A3773&token=deep_t3_pair_333&label=Work%20T3")
        )
        let t3Outcome = await controller.handleDeepLink(t3DeepLink)
        #expect(t3Outcome == "Paired with T3 Code (1 thread).")
        #expect(controller.isT3Paired == true)
        #expect(controller.t3Connected == true)
        #expect(controller.t3Snapshot.threads.count == 1)
        #expect(controller.settings.t3Code.serverURL == "http://100.64.0.22:3773")
        #expect(controller.settings.t3Code.label == "Work T3")
        #expect(controller.keychain.load(.t3Code) == "deep_t3_bearer_444")
    }
}
