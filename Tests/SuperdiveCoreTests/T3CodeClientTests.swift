import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

// MARK: - Deterministic Test Doubles

private final class MockT3HTTPTransport: HTTPTransport {
    struct RecordedRequest: Sendable {
        var method: String
        var url: URL
        var headers: [String: String]
        var body: Data?
    }

    private let recorded = Mutex<[RecordedRequest]>([])
    private let handler: @Sendable (URLRequest) throws -> (Int, String)

    init(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, String)) {
        self.handler = handler
    }

    var requests: [RecordedRequest] {
        recorded.withLock { $0 }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(string: "http://127.0.0.1:3773")!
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
        let (status, body) = try handler(request)
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(body.utf8), response)
    }
}

private final class MockT3WebSocketConnection: T3CodeWebSocketConnection {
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
        let next: String? = state.withLock { state in
            guard !state.incomingQueue.isEmpty else { return nil }
            return state.incomingQueue.removeFirst()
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

private final class MockT3WebSocketTransport: T3CodeWebSocketTransport {
    struct Attempt: Sendable {
        var url: URL
        var headers: [String: String]
        var connection: MockT3WebSocketConnection
    }

    private let state = Mutex<[Attempt]>([])
    private let responder: @Sendable (URL, [String: String], String) throws -> [String]

    init(responder: @escaping @Sendable (URL, [String: String], String) throws -> [String]) {
        self.responder = responder
    }

    var attempts: [Attempt] { state.withLock { $0 } }

    var allSentFrames: [String] {
        state.withLock { $0.flatMap { $0.connection.sentFrames } }
    }

    func connect(url: URL, headers: [String: String]) async throws -> any T3CodeWebSocketConnection {
        let responder = self.responder
        let connection = MockT3WebSocketConnection { frame in
            try responder(url, headers, frame)
        }
        state.withLock {
            $0.append(Attempt(url: url, headers: headers, connection: connection))
        }
        return connection
    }
}

private func parseJSONDict(_ data: Data?) throws -> [String: Any] {
    let raw = try #require(data)
    return try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
}

private func parseJSONDict(_ string: String) throws -> [String: Any] {
    try parseJSONDict(Data(string.utf8))
}

// MARK: - Settings & Pairing Link Tests

@Suite struct T3CodeModelTests {
    @Test func settingsDefaultsAndBackwardCompatibleDecoding() throws {
        let defaults = T3CodeSettings()
        #expect(!defaults.enabled)
        #expect(defaults.serverURL == "")
        #expect(defaults.label == "")
        #expect(defaults.defaultProjectID == nil)
        #expect(defaults.defaultThreadID == nil)
        #expect(defaults.normalizedServerURL == nil)

        // Older config lacking all keys keeps defaults cleanly.
        let decodedEmpty = try JSONDecoder().decode(T3CodeSettings.self, from: Data("{}".utf8))
        #expect(decodedEmpty == defaults)

        let configured = T3CodeSettings(
            enabled: true,
            serverURL: "http://127.0.0.1:3773/",
            label: "Studio Mac",
            defaultProjectID: "proj-1",
            defaultThreadID: "thread-2"
        )
        #expect(configured.normalizedServerURL?.absoluteString == "http://127.0.0.1:3773")

        let encoded = try JSONEncoder().encode(configured)
        let jsonString = String(decoding: encoded, as: UTF8.self).lowercased()
        #expect(!jsonString.contains("token"), "T3CodeSettings must never store tokens")
        #expect(!jsonString.contains("bearer"), "T3CodeSettings must never store bearer credentials")

        let roundTripped = try JSONDecoder().decode(T3CodeSettings.self, from: encoded)
        #expect(roundTripped == configured)
    }

    @Test func parsesWebPairingURLsWithFragmentAndQuery() throws {
        let hashLink = try #require(T3CodePairingLink.parse("http://127.0.0.1:3773/pair#token=pair_tok_12345678"))
        #expect(hashLink.serverURL.absoluteString == "http://127.0.0.1:3773")
        #expect(hashLink.token == "pair_tok_12345678")
        #expect(hashLink.label == nil)

        let httpsHash = try #require(
            T3CodePairingLink.parse("https://t3.example.com/pair#token=tok_https_99&label=Studio%20Mac")
        )
        #expect(httpsHash.serverURL.absoluteString == "https://t3.example.com")
        #expect(httpsHash.token == "tok_https_99")
        #expect(httpsHash.label == "Studio Mac")

        let querySubpath = try #require(
            T3CodePairingLink.parse("https://t3.example.com/app/pair?pairingToken=query_tok_88")
        )
        #expect(querySubpath.serverURL.absoluteString == "https://t3.example.com/app")
        #expect(querySubpath.token == "query_tok_88")
    }

    @Test func parsesDeepLinksAndJSONQRPayloadsAndBareTokens() throws {
        let deepURL = try #require(
            T3CodePairingLink.parse("t3code://pair?url=http%3A%2F%2F127.0.0.1%3A3773&token=deep_tok_123&label=Local")
        )
        #expect(deepURL.serverURL.absoluteString == "http://127.0.0.1:3773")
        #expect(deepURL.token == "deep_tok_123")
        #expect(deepURL.label == "Local")

        let deepPairingURL = try #require(
            T3CodePairingLink.parse(
                "t3code://pair?pairingUrl=https%3A%2F%2Fmac.tailnet.ts.net%2Fpair%23token%3Dpair_v2_999&label=MacBook"
            )
        )
        #expect(deepPairingURL.serverURL.absoluteString == "https://mac.tailnet.ts.net")
        #expect(deepPairingURL.token == "pair_v2_999")
        #expect(deepPairingURL.label == "MacBook")

        let nestedHostedWebURL = try #require(
            T3CodePairingLink.parse(
                "https://app.t3.codes/pair?pairingUrl=http%3A%2F%2F192.168.1.42%3A3773%2Fpair%23token%3Dlan_tok_555"
            )
        )
        #expect(nestedHostedWebURL.serverURL.absoluteString == "http://192.168.1.42:3773")
        #expect(nestedHostedWebURL.token == "lan_tok_555")

        let deepHostPort = try #require(
            T3CodePairingLink.parse("t3code://pair?host=100.64.0.12&port=3773&pairingToken=tailscale_tok_77")
        )
        #expect(deepHostPort.serverURL.absoluteString == "http://100.64.0.12:3773")
        #expect(deepHostPort.token == "tailscale_tok_77")

        let deepHTTPSCode = try #require(
            T3CodePairingLink.parse("t3code://pair?host=dev.example.com&port=443&code=code_https_443")
        )
        #expect(deepHTTPSCode.serverURL.absoluteString == "https://dev.example.com")
        #expect(deepHTTPSCode.token == "code_https_443")

        let jsonURL = try #require(
            T3CodePairingLink.parse(#"{"url":"http://192.168.1.5:3773/pair","token":"json_tok_12345","label":"Home"}"#)
        )
        #expect(jsonURL.serverURL.absoluteString == "http://192.168.1.5:3773")
        #expect(jsonURL.token == "json_tok_12345")
        #expect(jsonURL.label == "Home")

        let jsonHostPort = try #require(
            T3CodePairingLink.parse(#"{"host":"10.0.0.9","port":3773,"code":"json_host_code"}"#)
        )
        #expect(jsonHostPort.serverURL.absoluteString == "http://10.0.0.9:3773")
        #expect(jsonHostPort.token == "json_host_code")

        let bareDefault = try #require(T3CodePairingLink.parse("  bare_token_123456  "))
        #expect(bareDefault.serverURL.absoluteString == "http://127.0.0.1:3773")
        #expect(bareDefault.token == "bare_token_123456")

        let bareCustom = try #require(
            T3CodePairingLink.parse("bare_token_abcdef", fallbackServerURL: "http://10.0.0.5:4100/")
        )
        #expect(bareCustom.serverURL.absoluteString == "http://10.0.0.5:4100")
        #expect(bareCustom.token == "bare_token_abcdef")
    }

    @Test(arguments: [
        "",
        "   ",
        "short77",
        "has spaces inside token",
        "http://127.0.0.1:3773",
        "https://example.com/pair",
        "t3code://pair?url=http%3A%2F%2F127.0.0.1%3A3773",
        "{not valid json}",
    ])
    func rejectsInvalidPairingInputs(raw: String) {
        #expect(T3CodePairingLink.parse(raw) == nil)
    }

    @Test func pairingLinkDescriptionNeverLeaksToken() throws {
        let link = try #require(T3CodePairingLink.parse("http://127.0.0.1:3773/pair#token=super_secret_pair_token"))
        #expect(!String(describing: link).contains("super_secret_pair_token"))
        #expect(!String(reflecting: link).contains("super_secret_pair_token"))
    }

    @Test func snapshotSmartThreadAndProjectMatching() {
        let snapshot = T3CodeSnapshot(
            projects: [
                T3CodeProject(id: "p1", name: "Superdive", workspaceRoot: "/Users/dev/skyclone"),
                T3CodeProject(id: "p2", name: "Marketing Site", workspaceRoot: "/Users/dev/site"),
            ],
            threads: [
                T3CodeThread(id: "t1", projectId: "p1", title: "Fix Swift 6 build errors", status: "running", updatedAt: "2026-04-01T10:00:00Z"),
                T3CodeThread(id: "t2", projectId: "p1", title: "Refactor OAuth authentication flow", status: "idle", updatedAt: "2026-04-01T11:00:00Z"),
                T3CodeThread(id: "t3", projectId: "p2", title: "Landing page hero copy", status: "idle", updatedAt: "2026-04-01T09:00:00Z"),
            ]
        )

        #expect(snapshot.matchThread(named: "Fix Swift 6 build errors")?.id == "t1")
        #expect(snapshot.matchThread(named: "swift 6 build")?.id == "t1")
        #expect(snapshot.matchThread(named: "auth refactor")?.id == "t2")
        // Matches via project workspace basename ("skyclone") and picks the most recently updated matching thread.
        #expect(snapshot.matchThread(named: "skyclone")?.id == "t2")
        #expect(snapshot.matchThread(named: "marketing")?.id == "t3")
        #expect(snapshot.matchThread(named: "nonexistent quantum engine") == nil)

        #expect(snapshot.matchProject(named: "skyclone")?.id == "p1")
        #expect(snapshot.matchProject(named: "marketing")?.id == "p2")
        #expect(snapshot.matchProject(named: "unknown") == nil)
    }

    /// A subagent in the same project updates more often than the user's thread; a name both fit equally picks the
    /// user's. One the name fits better still wins.
    @Test func equalMatchesPickTheUsersThreadOverOneAnAgentStarted() {
        let snapshot = T3CodeSnapshot(
            projects: [T3CodeProject(id: "p1", name: "Superdive", workspaceRoot: "/Users/dev/skyclone")],
            threads: [
                T3CodeThread(id: "mine", projectId: "p1", title: "Voice fixes", updatedAt: "2026-12-18T01:00:00Z"),
                T3CodeThread(id: "agent", projectId: "p1", title: "Explore logs", updatedAt: "2026-12-18T05:00:00Z",
                             agentSpawned: true),
            ]
        )
        #expect(snapshot.matchThread(named: "skyclone")?.id == "mine")
        #expect(snapshot.matchThread(named: "explore logs")?.id == "agent")
    }
}

// MARK: - Voice Command Grammar Tests (English & Estonian)

@Suite struct T3CodeVoiceCommandTests {
    @Test(arguments: [
        // List threads (English + Estonian)
        ("list t3 threads", T3CodeVoiceCommand.listThreads),
        ("list t3 code threads", .listThreads),
        ("what's running in t3 code", .listThreads),
        ("What's running in T3 Code?", .listThreads),
        ("näita t3 threade", .listThreads),
        ("mis t3 code'is toimub", .listThreads),
        ("Hey Superdive, mis t3 code'is toimub?", .listThreads),
        // Send to default thread (English + Estonian)
        ("tell t3 code fix the build", .sendToThread(target: nil, message: "fix the build")),
        ("ask t3 code to run tests", .sendToThread(target: nil, message: "run tests")),
        ("send to t3 code: check logs", .sendToThread(target: nil, message: "check logs")),
        ("ütle t3 code'ile paranda testid", .sendToThread(target: nil, message: "paranda testid")),
        ("Palun ütle t3 code'ile paranda testid.", .sendToThread(target: nil, message: "paranda testid")),
        ("tell t3 code fix SwiftUI NavigationStack.", .sendToThread(target: nil, message: "fix SwiftUI NavigationStack")),
        // Send to targeted thread (English + Estonian)
        ("tell t3 thread skyclone to run tests", .sendToThread(target: "skyclone", message: "run tests")),
        ("tell t3 code thread skyclone: check build logs", .sendToThread(target: "skyclone", message: "check build logs")),
        ("ütle t3 threadile skyclone: paranda testid", .sendToThread(target: "skyclone", message: "paranda testid")),
        // Create thread (English + Estonian)
        ("new t3 thread: add dark mode", .createThread(project: nil, prompt: "add dark mode")),
        ("start a t3 thread to refactor auth", .createThread(project: nil, prompt: "refactor auth")),
        ("uus t3 thread: lisa tume teema", .createThread(project: nil, prompt: "lisa tume teema")),
        ("new t3 thread in skyclone: add dark mode", .createThread(project: "skyclone", prompt: "add dark mode")),
        ("uus t3 thread projektis skyclone: lisa tume teema", .createThread(project: "skyclone", prompt: "lisa tume teema")),
        // Interrupt thread (English + Estonian)
        ("stop t3 thread", .interruptThread(target: nil)),
        ("stop t3 code", .interruptThread(target: nil)),
        ("interrupt t3 code", .interruptThread(target: nil)),
        ("peata t3 thread", .interruptThread(target: nil)),
        ("stop t3 thread skyclone", .interruptThread(target: "skyclone")),
        ("peata t3 thread skyclone", .interruptThread(target: "skyclone")),
        // Open / visit thread (English + Estonian)
        ("open t3 thread skyclone", .openThread(target: "skyclone")),
        ("switch to t3 thread skyclone", .openThread(target: "skyclone")),
        ("ava t3 thread skyclone", .openThread(target: "skyclone")),
        ("open t3 code thread Skyclone", .openThread(target: "Skyclone")),
        // Thread status / latest reply (English + Estonian)
        ("what did t3 say", .threadStatus(target: nil)),
        ("What did T3 Code say?", .threadStatus(target: nil)),
        ("what did the t3 thread say", .threadStatus(target: nil)),
        ("is t3 done", .threadStatus(target: nil)),
        ("what's t3 doing", .threadStatus(target: nil)),
        ("t3 status", .threadStatus(target: nil)),
        ("read the last t3 reply", .threadStatus(target: nil)),
        ("mida t3 ütles", .threadStatus(target: nil)),
        ("kas t3 on valmis", .threadStatus(target: nil)),
        ("what did t3 thread skyclone say", .threadStatus(target: "skyclone")),
        ("what did the skyclone t3 thread say", .threadStatus(target: "skyclone")),
        ("is t3 thread skyclone done", .threadStatus(target: "skyclone")),
        ("status of t3 thread voice fixes", .threadStatus(target: "voice fixes")),
        ("mida t3 thread skyclone ütles", .threadStatus(target: "skyclone")),
    ])
    func parsesEnglishAndEstonianT3CodeVoiceCommands(utterance: String, expected: T3CodeVoiceCommand) {
        #expect(T3CodeVoiceCommand.parse(utterance) == expected)
    }

    /// Speech-to-text often writes "T3" out ("T three", "tea three code"): the commands still reach the server.
    @Test(arguments: [
        ("tell T three code to run the tests", T3CodeVoiceCommand.sendToThread(target: nil, message: "run the tests")),
        ("tell tea three code to run the tests", .sendToThread(target: nil, message: "run the tests")),
        ("tell tee three thread skyclone to run tests", .sendToThread(target: "skyclone", message: "run tests")),
        ("list T three threads", .listThreads),
        ("what did T. 3 say", .threadStatus(target: nil)),
        ("stop the T-three thread", .interruptThread(target: nil)),
        ("open T three thread skyclone", .openThread(target: "skyclone")),
    ])
    func readsSpokenSpellingsOfT3(utterance: String, expected: T3CodeVoiceCommand) {
        #expect(T3CodeVoiceCommand.parse(utterance) == expected)
    }

    @Test func onlyOpeningAThreadNeedsTheScreen() {
        #expect(!T3CodeVoiceCommand.openThread(target: "x").leavesScreenAlone)
        #expect(T3CodeVoiceCommand.listThreads.leavesScreenAlone)
        #expect(T3CodeVoiceCommand.sendToThread(target: nil, message: "x").leavesScreenAlone)
        #expect(T3CodeVoiceCommand.threadStatus(target: nil).leavesScreenAlone)
        #expect(T3CodeVoiceCommand.interruptThread(target: nil).leavesScreenAlone)
    }

    @Test(arguments: [
        "open T3 Code",
        "open t3 code",
        "switch to T3 Code",
        "launch T3 Code",
        "ava T3 Code",
        "open t3",
        "open t3 thread",
        "open Safari",
        "stop",
        "tell Alex to run tests",
        "new thread in Slack",
        "what's running in Xcode",
        "open T three code",
        "open tea three code",
        "ask tea three questions",
        "what did Alex say",
        "is the build done",
    ])
    func doesNotSwallowAppOpenOrUnrelatedCommands(utterance: String) {
        #expect(T3CodeVoiceCommand.parse(utterance) == nil)
    }
}

// MARK: - T3CodeClient Protocol Tests (Mocked HTTP + WebSocket)

@Suite struct T3CodeClientTests {
    private let baseURL = URL(string: "http://127.0.0.1:3773")!

    @Test func pairingExchangesTokenAtPrimaryV2OAuthTokenEndpoint() async throws {
        let http = MockT3HTTPTransport { request in
            #expect(request.url?.path == "/oauth/token")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
            let formBody = String(decoding: try #require(request.httpBody), as: UTF8.self)
            var components = URLComponents()
            components.percentEncodedQuery = formBody
            let params = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            #expect(params["grant_type"] == "urn:ietf:params:oauth:grant-type:token-exchange")
            #expect(params["subject_token"] == "pair_secret_v2_123")
            #expect(params["subject_token_type"] == "urn:t3:params:oauth:token-type:environment-bootstrap")
            #expect(params["requested_token_type"] == "urn:ietf:params:oauth:token-type:access_token")
            #expect(params["client_label"] == "Superdive")
            return (
                200,
                #"{"access_token":"durable_v2_bearer_999","issued_token_type":"urn:ietf:params:oauth:token-type:access_token","token_type":"Bearer","expires_in":2592000,"scope":"orchestration:read orchestration:operate"}"#
            )
        }
        let ws = MockT3WebSocketTransport { _, _, _ in [] }
        let client = T3CodeClient(http: http, webSocket: ws)

        let link = try #require(T3CodePairingLink.parse("http://127.0.0.1:3773/pair#token=pair_secret_v2_123"))
        let result = try await client.pair(with: link)
        #expect(result.serverURL.absoluteString == "http://127.0.0.1:3773")
        #expect(result.bearerToken == "durable_v2_bearer_999")
        #expect(http.requests.count == 1)
    }

    @Test func pairingFallsBackToLegacyBootstrapEndpointsOnOAuth404() async throws {
        let http = MockT3HTTPTransport { request in
            switch request.url?.path {
            case "/oauth/token":
                return (404, #"{"error":"not found"}"#)
            case "/api/auth/bootstrap/bearer":
                let body = try parseJSONDict(request.httpBody)
                #expect(body["credential"] as? String == "pair_tok_v1")
                #expect(body["token"] as? String == "pair_tok_v1")
                return (404, #"{"error":"not found"}"#)
            case "/api/auth/bootstrap":
                return (200, #"{"sessionToken":"fallback_session_tok"}"#)
            default:
                return (500, "{}")
            }
        }
        let ws = MockT3WebSocketTransport { _, _, _ in [] }
        let client = T3CodeClient(http: http, webSocket: ws)

        let link = T3CodePairingLink(serverURL: baseURL, token: "pair_tok_v1")
        let result = try await client.pair(with: link)
        #expect(result.bearerToken == "fallback_session_tok")
        #expect(http.requests.map(\.url.path) == ["/oauth/token", "/api/auth/bootstrap/bearer", "/api/auth/bootstrap"])
    }

    @Test func pairingAcceptsAlreadyExchangedBearerTokenViaAuthSession() async throws {
        let http = MockT3HTTPTransport { request in
            switch request.url?.path {
            case "/oauth/token":
                return (401, #"{"message":"invalid pairing code"}"#)
            case "/api/auth/session":
                #expect(request.httpMethod == "GET")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer already_valid_bearer")
                return (200, #"{"authenticated":true,"sessionId":"s1"}"#)
            default:
                return (404, "{}")
            }
        }
        let ws = MockT3WebSocketTransport { _, _, _ in [] }
        let client = T3CodeClient(http: http, webSocket: ws)

        let link = T3CodePairingLink(serverURL: baseURL, token: "already_valid_bearer")
        let result = try await client.pair(with: link)
        #expect(result.bearerToken == "already_valid_bearer")
        #expect(http.requests.map(\.url.path) == ["/oauth/token", "/api/auth/session"])
    }

    @Test func pairingGivesActionableGuidanceWhenPointedAtHostedAppT3Codes() async {
        let http = MockT3HTTPTransport { _ in (404, #"{"error":"not found"}"#) }
        let ws = MockT3WebSocketTransport { _, _, _ in [] }
        let client = T3CodeClient(http: http, webSocket: ws)

        do {
            _ = try await client.pair(
                with: T3CodePairingLink(serverURL: URL(string: "https://app.t3.codes")!, token: "secret_tok_9999")
            )
            Issue.record("expected 404 failure")
        } catch let error as SuperdiveError {
            #expect(error.description.contains("app.t3.codes"))
            #expect(error.description.contains("t3 pair"))
            #expect(!error.description.contains("secret_tok_9999"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func pairingRejectsUnauthenticatedSessionAndNeverLeaksToken() async {
        let secret = "pair_secret_never_leak_42"
        let http = MockT3HTTPTransport { request in
            switch request.url?.path {
            case "/oauth/token":
                return (401, #"{"message":"rejected \#(secret)"}"#)
            case "/api/auth/session":
                return (200, #"{"authenticated":false}"#)
            default:
                return (404, "{}")
            }
        }
        let ws = MockT3WebSocketTransport { _, _, _ in [] }
        let client = T3CodeClient(http: http, webSocket: ws)

        do {
            _ = try await client.pair(with: T3CodePairingLink(serverURL: baseURL, token: secret))
            Issue.record("expected pairing failure")
        } catch let error as SuperdiveError {
            #expect(!error.description.contains(secret))
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }

    @Test func v2ShellSnapshotFetchesProjectsThreadsAndLatestVisibleMessage() async throws {
        let http = MockT3HTTPTransport { request in
            #expect(request.url?.path == "/api/orchestration/shell")
            #expect(request.url?.query == "omitIdleSubagents=1")
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer v2_bearer")
            #expect(request.value(forHTTPHeaderField: "x-t3-orchestration-protocol") == "2")
            return (
                200,
                """
                {
                  "projects": [
                    { "id": "proj-1", "title": "Superdive", "workspaceRoot": "/Users/dev/skyclone" }
                  ],
                  "threads": [
                    {
                      "id": "thr-1",
                      "projectId": "proj-1",
                      "title": "CarPlay companion",
                      "status": "running",
                      "updatedAt": "2026-12-16T12:00:00Z",
                      "modelSelection": { "instanceId": "codex-default", "model": "gpt-6.3-astra" },
                      "latestVisibleMessage": { "id": "m1", "role": "assistant", "text": "Building CarPlay target" }
                    }
                  ]
                }
                """
            )
        }
        let ws = MockT3WebSocketTransport { _, _, _ in
            Issue.record("WebSocket must not be opened when GET /api/orchestration/shell succeeds")
            return []
        }

        let client = T3CodeClient(http: http, webSocket: ws)
        let snapshot = try await client.snapshot(serverURL: baseURL, bearerToken: "v2_bearer")
        #expect(snapshot.projects == [
            T3CodeProject(id: "proj-1", name: "Superdive", workspaceRoot: "/Users/dev/skyclone"),
        ])
        #expect(snapshot.threads == [
            T3CodeThread(
                id: "thr-1",
                projectId: "proj-1",
                title: "CarPlay companion",
                status: "running",
                updatedAt: "2026-12-16T12:00:00Z",
                latestTurnSummary: "Building CarPlay target"
            ),
        ])
        #expect(ws.attempts.isEmpty)
    }

    @Test func effectRPCSnapshotFallsBackToWebSocketWhenShellEndpointReturns404() async throws {
        let http = MockT3HTTPTransport { request in
            switch request.url?.path {
            case "/api/orchestration/shell":
                return (404, #"{"error":"not found"}"#)
            case "/api/auth/websocket-ticket/rpc":
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer bearer_xyz")
                return (200, #"{"ticket":"ws_ticket_abc"}"#)
            default:
                return (404, "{}")
            }
        }

        let ws = MockT3WebSocketTransport { url, headers, frame in
            #expect(url.scheme == "ws")
            #expect(url.path == "/ws")
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let queryMap = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            #expect(queryMap["orchestrationProtocol"] == "2")
            #expect(queryMap["wsTicket"] == "ws_ticket_abc")
            #expect(headers["Authorization"] == "Bearer bearer_xyz")

            let req = try parseJSONDict(frame)
            #expect(req["_tag"] as? String == "Request")
            #expect(req["tag"] as? String == "orchestration.getSnapshot")
            let reqID = try #require(req["id"] as? String)

            let pong = #"{"_tag":"Pong"}"#
            let response = """
            {
              "_tag": "Exit",
              "requestId": "\(reqID)",
              "exit": {
                "_tag": "Success",
                "value": {
                  "projects": [
                    { "id": "proj-1", "title": "Superdive", "cwd": "/Users/dev/skyclone" }
                  ],
                  "threads": [
                    {
                      "id": "thr-1",
                      "projectId": "proj-1",
                      "title": "T3 Code pairing",
                      "workState": "running",
                      "updatedAt": "2026-04-01T12:00:00Z",
                      "latestTurnSummary": "Running unit tests"
                    }
                  ]
                }
              }
            }
            """
            return [pong, response]
        }

        let client = T3CodeClient(http: http, webSocket: ws)
        let snapshot = try await client.snapshot(serverURL: baseURL, bearerToken: "bearer_xyz")

        #expect(snapshot.projects == [
            T3CodeProject(id: "proj-1", name: "Superdive", workspaceRoot: "/Users/dev/skyclone"),
        ])
        #expect(snapshot.threads == [
            T3CodeThread(
                id: "thr-1",
                projectId: "proj-1",
                title: "T3 Code pairing",
                status: "running",
                updatedAt: "2026-04-01T12:00:00Z",
                latestTurnSummary: "Running unit tests"
            ),
        ])
        #expect(ws.attempts.count == 1)
        #expect(ws.attempts[0].connection.isClosed)
    }

    @Test func effectRPCSupportsBatchedChunkFramesAndWsTicketKey() async throws {
        let http = MockT3HTTPTransport { request in
            if request.url?.path == "/api/orchestration/shell" {
                return (404, "{}")
            }
            return (200, #"{"wsTicket":"ws_ticket_chunk"}"#)
        }
        let ws = MockT3WebSocketTransport { _, _, frame in
            let req = try parseJSONDict(frame)
            let reqID = try #require(req["id"] as? String)
            return [
                """
                [
                  {
                    "_tag": "Chunk",
                    "requestId": "\(reqID)",
                    "values": [
                      {
                        "projects": [{ "id": "p-chunk", "name": "Demo", "workspaceRoot": "/tmp/demo" }],
                        "threads": [{ "id": "t-chunk", "projectId": "p-chunk", "title": "Chunk Thread", "status": "idle" }]
                      }
                    ]
                  }
                ]
                """
            ]
        }

        let client = T3CodeClient(http: http, webSocket: ws)
        let snapshot = try await client.snapshot(serverURL: baseURL, bearerToken: "bearer_chunk")
        #expect(snapshot.projects.first?.id == "p-chunk")
        #expect(snapshot.threads.first?.title == "Chunk Thread")
    }

    @Test func effectRPCDispatchesV2LaunchMessageDispatchStopAndVisitCommands() async throws {
        let http = MockT3HTTPTransport { request in
            switch request.url?.path {
            case "/api/orchestration/shell":
                return (
                    200,
                    #"{"projects":[{"id":"proj-1","title":"Superdive"}],"threads":[{"id":"thr-9","projectId":"proj-1","title":"Existing","status":"idle","modelSelection":{"instanceId":"codex-1","model":"gpt-6.3-astra"}}]}"#
                )
            default:
                return (200, #"{"ticket":"tkt_cmd"}"#)
            }
        }
        let ws = MockT3WebSocketTransport { _, _, frame in
            let req = try parseJSONDict(frame)
            let reqID = try #require(req["id"] as? String)
            return [#"{"_tag":"Exit","requestId":"\#(reqID)","exit":{"_tag":"Success","value":{"ok":true,"sequence":1}}}"#]
        }

        let idCounter = Mutex<Int>(0)
        let client = T3CodeClient(http: http, webSocket: ws) {
            idCounter.withLock { count in
                count += 1
                return "id-\(count)"
            }
        }

        // 1. createThread sends V2 `orchestration.launchThread` using the server's active modelSelection.
        let createdThreadID = try await client.createThread(
            prompt: "Add dark mode support",
            projectID: "proj-1",
            title: "Dark mode",
            serverURL: baseURL,
            bearerToken: "bearer_1"
        )
        #expect(createdThreadID == "id-1")

        // 2. sendMessage sends V2 `message.dispatch`.
        try await client.sendMessage("Run swift test", threadID: "thr-9", serverURL: baseURL, bearerToken: "bearer_1")

        // 3. interruptThread sends V2 `thread.stop`.
        try await client.interruptThread(threadID: "thr-9", serverURL: baseURL, bearerToken: "bearer_1")

        // 4. visitThread sends `thread.visit` with `visitedAt` + `opened`.
        try await client.visitThread(threadID: "thr-9", serverURL: baseURL, bearerToken: "bearer_1")

        let frames = try ws.allSentFrames.map { try parseJSONDict($0) }
        #expect(frames.count == 4)

        #expect(frames[0]["tag"] as? String == "orchestration.launchThread")
        let launchPayload = try #require(frames[0]["payload"] as? [String: Any])
        #expect(launchPayload["projectId"] as? String == "proj-1")
        #expect(launchPayload["threadId"] as? String == createdThreadID)
        #expect(launchPayload["title"] as? String == "Dark mode")
        let modelSel = try #require(launchPayload["modelSelection"] as? [String: Any])
        #expect(modelSel["instanceId"] as? String == "codex-1")
        #expect(modelSel["model"] as? String == "gpt-6.3-astra")
        let initMsg = try #require(launchPayload["initialMessage"] as? [String: Any])
        #expect(initMsg["text"] as? String == "Add dark mode support")

        #expect(frames[1]["tag"] as? String == "orchestration.dispatchCommand")
        let sendPayload = try #require(frames[1]["payload"] as? [String: Any])
        #expect(sendPayload["type"] as? String == "message.dispatch")
        #expect(sendPayload["threadId"] as? String == "thr-9")
        #expect(sendPayload["text"] as? String == "Run swift test")
        #expect(sendPayload["createdBy"] as? String == "user")

        #expect(frames[2]["tag"] as? String == "orchestration.dispatchCommand")
        let stopPayload = try #require(frames[2]["payload"] as? [String: Any])
        #expect(stopPayload["type"] as? String == "thread.stop")
        #expect(stopPayload["threadId"] as? String == "thr-9")

        #expect(frames[3]["tag"] as? String == "orchestration.dispatchCommand")
        let visitPayload = try #require(frames[3]["payload"] as? [String: Any])
        #expect(visitPayload["type"] as? String == "thread.visit")
        #expect(visitPayload["threadId"] as? String == "thr-9")
        #expect((visitPayload["visitedAt"] as? String)?.isEmpty == false)
        #expect(visitPayload["opened"] as? Bool == true)
    }

    @Test func effectRPCFailureRedactsSecretsFromErrorMessages() async {
        let bearer = "secret_bearer_token_do_not_expose"
        let ticket = "secret_ws_ticket_do_not_expose"
        let http = MockT3HTTPTransport { _ in (200, #"{"ticket":"\#(ticket)"}"#) }
        let ws = MockT3WebSocketTransport { _, _, frame in
            let req = try parseJSONDict(frame)
            let reqID = try #require(req["id"] as? String)
            return [
                """
                {
                  "_tag": "Exit",
                  "requestId": "\(reqID)",
                  "exit": {
                    "_tag": "Failure",
                    "cause": {
                      "_tag": "Fail",
                      "error": { "message": "Thread not found for \(bearer) and \(ticket)" }
                    }
                  }
                }
                """
            ]
        }

        let client = T3CodeClient(http: http, webSocket: ws)
        do {
            try await client.interruptThread(threadID: "missing", serverURL: baseURL, bearerToken: bearer)
            Issue.record("expected RPC failure")
        } catch let error as SuperdiveError {
            #expect(error.description.contains("Thread not found"))
            #expect(!error.description.contains(bearer))
            #expect(!error.description.contains(ticket))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func fallsBackToHTTPDispatchAndSnapshotWhenWebSocketTicketReturns404() async throws {
        let http = MockT3HTTPTransport { request in
            switch request.url?.path {
            case "/api/orchestration/shell", "/api/auth/websocket-ticket/rpc", "/api/auth/websocket-ticket":
                return (404, #"{"error":"not found"}"#)
            case "/api/orchestration/snapshot":
                #expect(request.httpMethod == "GET")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer v1_bearer")
                return (200, #"{"projects":[{"id":"p1","name":"V1 Project"}],"threads":[{"id":"t1","projectId":"p1","title":"V1 Thread","status":"idle"}]}"#)
            case "/api/orchestration/dispatch":
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer v1_bearer")
                return (200, #"{"ok":true}"#)
            default:
                return (404, "{}")
            }
        }
        let ws = MockT3WebSocketTransport { _, _, _ in
            Issue.record("WebSocket transport must not be called when ticket endpoint returns 404")
            return []
        }

        let client = T3CodeClient(http: http, webSocket: ws)

        let snapshot = try await client.snapshot(serverURL: baseURL, bearerToken: "v1_bearer")
        #expect(snapshot.projects.count == 1)
        #expect(snapshot.threads.first?.title == "V1 Thread")

        try await client.sendMessage("Check CI logs", threadID: "t1", serverURL: baseURL, bearerToken: "v1_bearer")
        try await client.interruptThread(threadID: "t1", serverURL: baseURL, bearerToken: "v1_bearer")

        #expect(ws.attempts.isEmpty)

        let dispatchRequests = http.requests.filter { $0.url.path == "/api/orchestration/dispatch" }
        #expect(dispatchRequests.count == 2)

        let firstPayload = try parseJSONDict(dispatchRequests[0].body)
        #expect(firstPayload["type"] as? String == "thread.turn.start")
        #expect(firstPayload["threadId"] as? String == "t1")
        let message = try #require(firstPayload["message"] as? [String: Any])
        #expect(message["text"] as? String == "Check CI logs")

        let secondPayload = try parseJSONDict(dispatchRequests[1].body)
        #expect(secondPayload["type"] as? String == "thread.turn.interrupt")
        #expect(secondPayload["threadId"] as? String == "t1")
    }

    @Test func shellSnapshotMarksThreadsAnAgentStarted() async throws {
        let http = MockT3HTTPTransport { _ in
            (200, """
            {"projects":[],"threads":[
              {"id":"user-1","title":"Voice fixes","createdBy":"user","creationSource":"web","lineage":{}},
              {"id":"import:codex:1","title":"Imported","createdBy":"system","creationSource":"server"},
              {"id":"thread:subagent:1","title":"Explore","createdBy":"agent","lineage":{"relationshipToParent":"subagent"}},
              {"id":"thread:delegated-task:1","title":"Review","createdBy":"agent","creationSource":"mcp"},
              {"id":"odd","title":"Child","lineage":{"relationshipToParent":"subagent"}}
            ]}
            """)
        }
        let client = T3CodeClient(http: http, webSocket: MockT3WebSocketTransport { _, _, _ in [] })
        let snapshot = try await client.snapshot(serverURL: baseURL, bearerToken: "v2_bearer")
        #expect(snapshot.threads.map(\.agentSpawned) == [false, false, true, true, true])
    }

    @Test func shellSnapshotAsksAgainWithoutTheSlimQueryWhenTheServerRefusesIt() async throws {
        let http = MockT3HTTPTransport { request in
            #expect(request.url?.path == "/api/orchestration/shell")
            if request.url?.query != nil {
                return (400, #"{"error":"unknown query"}"#)
            }
            return (200, #"{"projects":[],"threads":[{"id":"thr-1","title":"Build","status":"idle"}]}"#)
        }
        let ws = MockT3WebSocketTransport { _, _, _ in
            Issue.record("WebSocket must not be opened when the shell answers")
            return []
        }
        let client = T3CodeClient(http: http, webSocket: ws)
        let snapshot = try await client.snapshot(serverURL: baseURL, bearerToken: "v2_bearer")
        #expect(snapshot.threads.map(\.id) == ["thr-1"])
        #expect(http.requests.map(\.url.query) == ["omitIdleSubagents=1", nil])
    }

    @Test func latestReplyReadsTheNewestAssistantMessageFromTheBoundedThread() async throws {
        let http = MockT3HTTPTransport { request in
            #expect(request.url?.path == "/api/orchestration/threads/thr-1/bounded")
            #expect(request.url?.query == "deferWork=1&deferTurns=1")
            #expect(request.value(forHTTPHeaderField: "x-t3-orchestration-protocol") == "2")
            return (200, """
            {
              "snapshotSequence": 7,
              "projection": {
                "thread": { "id": "thr-1", "title": "Build" },
                "messages": [
                  { "role": "user", "text": "fix the build", "createdAt": "2026-12-18T01:00:00Z" },
                  { "role": "assistant", "text": "Looking.", "createdAt": "2026-12-18T01:00:05Z", "streaming": false },
                  { "role": "assistant", "text": "", "createdAt": "2026-12-18T01:00:09Z" },
                  { "role": "assistant", "text": "Fixed it: the test target was missing.", "createdAt": "2026-12-18T01:00:08Z", "streaming": false },
                  { "role": "user", "text": "thanks", "createdAt": "2026-12-18T01:00:10Z" }
                ]
              }
            }
            """)
        }
        let ws = MockT3WebSocketTransport { _, _, _ in [] }
        let client = T3CodeClient(http: http, webSocket: ws)
        let reply = try await client.latestReply(threadID: "thr-1", serverURL: baseURL, bearerToken: "v2_bearer")
        #expect(reply == T3CodeThreadReply(text: "Fixed it: the test target was missing.", streaming: false,
                                           createdAt: "2026-12-18T01:00:08Z"))
    }

    @Test func latestReplyIsNilForAThreadWithNoAnswerAndExplainsAnOldServer() async throws {
        let empty = MockT3HTTPTransport { _ in (200, #"{"projection":{"messages":[{"role":"user","text":"hi"}]}}"#) }
        let ws = MockT3WebSocketTransport { _, _, _ in [] }
        #expect(try await T3CodeClient(http: empty, webSocket: ws)
            .latestReply(threadID: "thr-1", serverURL: baseURL, bearerToken: "v2_bearer") == nil)

        let old = MockT3HTTPTransport { _ in (404, "") }
        await #expect(throws: SuperdiveError.self) {
            _ = try await T3CodeClient(http: old, webSocket: ws)
                .latestReply(threadID: "thr-1", serverURL: self.baseURL, bearerToken: "v2_bearer")
        }
    }
}

@Suite struct T3CodeReplyTextTests {
    @Test func statusSaysWhetherTheThreadIsStillWorkingThenItsReply() {
        let running = T3CodeThread(id: "t", title: "Build", status: "running")
        let done = T3CodeThread(id: "t", title: "Build", status: "completed")
        let failed = T3CodeThread(id: "t", title: "Build", status: "failed")
        let reply = T3CodeThreadReply(text: "**Fixed** the build.")
        #expect(T3CodeReplyText.status(of: running, reply: nil) == "Build is still working.")
        #expect(T3CodeReplyText.status(of: running, reply: reply) == "Build is still working. So far: Fixed the build.")
        #expect(T3CodeReplyText.status(of: done, reply: reply) == "Build: Fixed the build.")
        #expect(T3CodeReplyText.status(of: done, reply: nil) == "Build has no reply yet.")
        #expect(T3CodeReplyText.status(of: failed, reply: reply) == "Build failed. Fixed the build.")
        let stillWriting = T3CodeThreadReply(text: "Looking.", streaming: true)
        #expect(T3CodeReplyText.status(of: done, reply: stillWriting) == "Build is still working. So far: Looking.")
    }

    @Test func markdownReadsAsPlainSentences() {
        let markdown = """
        ## Done

        I fixed **two** bugs in `Pilot.swift`:
        - the [pause](https://example.com) state
        - the *stall* timer

        ```swift
        let x = 1
        ```
        | a | b |
        """
        #expect(T3CodeReplyText.spoken(markdown)
            == "Done. I fixed two bugs in Pilot.swift: the pause state. the stall timer.")
    }

    @Test func longRepliesStopAfterTheSentenceThatReachesTheLimit() {
        let text = "First sentence is here. Second one follows it. Third one is never read."
        #expect(T3CodeReplyText.spoken(text, maxCharacters: 30) == "First sentence is here. Second one follows it.")
        let unbroken = String(repeating: "word ", count: 100)
        let cut = T3CodeReplyText.spoken(unbroken, maxCharacters: 20)
        #expect(cut.hasSuffix("…"))
        #expect(cut.count <= 21)
    }
}
