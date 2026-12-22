import Foundation
import Synchronization
import Testing
import SuperdiveCore

// MARK: - Deterministic Test Double

private final class MockRemoteHTTPTransport: HTTPTransport {
    struct RecordedRequest: Sendable {
        var method: String
        var url: URL
        var headers: [String: String]
        var body: Data?
    }

    private let recorded = Mutex<[RecordedRequest]>([])
    private let handler: @Sendable (URLRequest) throws -> (Int, Data)

    init(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, String)) {
        self.handler = { request in
            let (status, text) = try handler(request)
            return (status, Data(text.utf8))
        }
    }

    init(dataHandler: @escaping @Sendable (URLRequest) throws -> (Int, Data)) {
        self.handler = dataHandler
    }

    var requests: [RecordedRequest] {
        recorded.withLock { $0 }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(string: "http://127.0.0.1:3842")!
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

private func parseJSONObject(_ data: Data?) throws -> [String: Any] {
    let raw = try #require(data)
    return try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
}

// MARK: - Settings & Model Tests

@Suite struct RemoteRelayModelTests {
    @Test func settingsDefaultsAndBackwardCompatibleDecoding() throws {
        let defaults = RemoteRelaySettings()
        #expect(RemoteRelaySettings.defaultPort == 3842)
        #expect(!defaults.enabled)
        #expect(defaults.port == 3842)
        #expect(defaults.serverURL == "")
        #expect(defaults.label == "")
        #expect(!defaults.allowRemoteApproval)
        #expect(defaults.normalizedServerURL == nil)

        // Empty JSON from an older config preserves every default.
        let decodedEmpty = try JSONDecoder().decode(RemoteRelaySettings.self, from: Data("{}".utf8))
        #expect(decodedEmpty == defaults)

        // Partial JSON with unknown future keys keeps missing defaults cleanly.
        let partialJSON = #"{"enabled":true,"serverURL":"http://100.64.0.9:3842/pair","futureFlag":123}"#
        let decodedPartial = try JSONDecoder().decode(RemoteRelaySettings.self, from: Data(partialJSON.utf8))
        #expect(decodedPartial.enabled)
        #expect(decodedPartial.port == 3842)
        #expect(decodedPartial.serverURL == "http://100.64.0.9:3842/pair")
        #expect(decodedPartial.normalizedServerURL?.absoluteString == "http://100.64.0.9:3842")
        #expect(decodedPartial.label == "")
        #expect(!decodedPartial.allowRemoteApproval)

        let configured = RemoteRelaySettings(
            enabled: true,
            port: 4100,
            serverURL: "https://studio-mac.ts.net/",
            label: "Studio Mac",
            allowRemoteApproval: false
        )
        #expect(configured.normalizedServerURL?.absoluteString == "https://studio-mac.ts.net")

        let encoded = try JSONEncoder().encode(configured)
        let jsonString = String(decoding: encoded, as: UTF8.self).lowercased()
        #expect(!jsonString.contains("token"), "RemoteRelaySettings must never store tokens")
        #expect(!jsonString.contains("bearer"), "RemoteRelaySettings must never store bearer tokens")

        let roundTripped = try JSONDecoder().decode(RemoteRelaySettings.self, from: encoded)
        #expect(roundTripped == configured)
    }

    /// Approving used to be on by default, and every save wrote that default. So an old `true` says nothing about what the
    /// user wants and counts as untouched; an old `false`, and anything chosen since, is theirs.
    @Test func approvingFromThePhoneIsOnOnlyWhenTheUserTurnedItOn() throws {
        func decode(_ json: String) throws -> RemoteRelaySettings {
            try JSONDecoder().decode(RemoteRelaySettings.self, from: Data(json.utf8))
        }
        #expect(try !decode(#"{"enabled":true,"port":3842,"allowRemoteApproval":true}"#).allowRemoteApproval)
        #expect(try !decode(#"{"enabled":true,"port":3842,"allowRemoteApproval":false}"#).allowRemoteApproval)
        #expect(try decode(#"{"enabled":true,"port":3842,"allowRemoteApproval":true}"#).enabled, "the rest is kept")
        for choice in [true, false] {
            let saved = try JSONEncoder().encode(RemoteRelaySettings(enabled: true, allowRemoteApproval: choice))
            #expect(try JSONDecoder().decode(RemoteRelaySettings.self, from: saved).allowRemoteApproval == choice)
        }
    }

    @Test func parsesDeepLinkPairingFormats() throws {
        let withURL = try #require(
            RemotePairingLink.parse("superdive://pair?url=http%3A%2F%2F192.168.1.42%3A3842&token=pair_tok_1234&label=Siim%27s%20Mac")
        )
        #expect(withURL.serverURL.absoluteString == "http://192.168.1.42:3842")
        #expect(withURL.token == "pair_tok_1234")
        #expect(withURL.label == "Siim's Mac")

        let withHostPortScheme = try #require(
            RemotePairingLink.parse("superdive://pair?host=mac.tailnet.ts.net&port=8443&scheme=https&token=ts_tok_9999&label=Office")
        )
        #expect(withHostPortScheme.serverURL.absoluteString == "https://mac.tailnet.ts.net:8443")
        #expect(withHostPortScheme.token == "ts_tok_9999")
        #expect(withHostPortScheme.label == "Office")

        let withHostPort443 = try #require(
            RemotePairingLink.parse("superdive://pair?host=relay.example.com&port=443&token=https_tok_443")
        )
        #expect(withHostPort443.serverURL.absoluteString == "https://relay.example.com")
        #expect(withHostPort443.token == "https_tok_443")

        let withHostHTTP = try #require(
            RemotePairingLink.parse("superdive://pair?host=100.64.0.5&port=3842&token=lan_tok_555")
        )
        #expect(withHostHTTP.serverURL.absoluteString == "http://100.64.0.5:3842")
        #expect(withHostHTTP.token == "lan_tok_555")
    }

    @Test func parsesWebPairingURLsWithHashAndQuery() throws {
        let hashLink = try #require(
            RemotePairingLink.parse("http://192.168.1.10:3842/pair#token=web_hash_token_1&label=MacBook%20Pro")
        )
        #expect(hashLink.serverURL.absoluteString == "http://192.168.1.10:3842")
        #expect(hashLink.token == "web_hash_token_1")
        #expect(hashLink.label == "MacBook Pro")

        let queryLink = try #require(
            RemotePairingLink.parse("https://mac.example.com:9443/pair?token=web_query_token_2")
        )
        #expect(queryLink.serverURL.absoluteString == "https://mac.example.com:9443")
        #expect(queryLink.token == "web_query_token_2")
        #expect(queryLink.label == nil)

        let subpathLink = try #require(
            RemotePairingLink.parse("https://mac.example.com/superdive/pair?token=subpath_tok_3")
        )
        #expect(subpathLink.serverURL.absoluteString == "https://mac.example.com/superdive")
        #expect(subpathLink.token == "subpath_tok_3")
    }

    @Test func parsesJSONQRPayloadsAndBareCodes() throws {
        let typedJSON = try #require(
            RemotePairingLink.parse(
                #"{"type":"superdive-pair","url":"http://100.64.0.15:3842","token":"json_tok_12345","label":"Home Mac"}"#
            )
        )
        #expect(typedJSON.serverURL.absoluteString == "http://100.64.0.15:3842")
        #expect(typedJSON.token == "json_tok_12345")
        #expect(typedJSON.label == "Home Mac")

        let minimalJSON = try #require(
            RemotePairingLink.parse(#"{"url":"https://relay.example.com/pair","token":"minimal_json_tok"}"#)
        )
        #expect(minimalJSON.serverURL.absoluteString == "https://relay.example.com")
        #expect(minimalJSON.token == "minimal_json_tok")
        #expect(minimalJSON.label == nil)

        let bareDefault = try #require(RemotePairingLink.parse("  abcd1234efgh  "))
        #expect(bareDefault.serverURL.absoluteString == "http://127.0.0.1:3842")
        #expect(bareDefault.token == "abcd1234efgh")
        #expect(bareDefault.label == nil)

        let bareCustom = try #require(
            RemotePairingLink.parse("custom_code_9876", fallbackServerURL: "http://10.0.0.25:4200/")
        )
        #expect(bareCustom.serverURL.absoluteString == "http://10.0.0.25:4200")
        #expect(bareCustom.token == "custom_code_9876")
    }

    @Test func qrPayloadStringEncodesAndRoundTrips() throws {
        let link = RemotePairingLink(
            serverURL: URL(string: "http://192.168.1.42:3842")!,
            token: "tok+abc/123=xyz&9",
            label: "Siim's MacBook Pro"
        )
        let payload = link.qrPayloadString
        #expect(payload.hasPrefix("superdive://pair?url="))
        #expect(payload.contains("url=http%3A%2F%2F192.168.1.42%3A3842"))
        #expect(payload.contains("&token="))
        #expect(payload.contains("&label="))

        let parsed = try #require(RemotePairingLink.parse(payload))
        #expect(parsed == link)

        let noLabelLink = RemotePairingLink(
            serverURL: URL(string: "https://mac.tailnet.ts.net")!,
            token: "plain_token_123456"
        )
        let noLabelPayload = noLabelLink.qrPayloadString
        #expect(!noLabelPayload.contains("label="))
        #expect(RemotePairingLink.parse(noLabelPayload) == noLabelLink)
    }

    @Test(arguments: [
        "",
        "   ",
        "short77",
        "code with spaces",
        "http://127.0.0.1:3842",
        "http://127.0.0.1:3842/pair",
        "superdive://pair?url=http%3A%2F%2F127.0.0.1%3A3842",
        "superdive://settings?token=abcdefgh1234",
        "superdive://pair?host=example.com&scheme=ftp&token=abcdefgh1234",
        "t3code://pair?url=http%3A%2F%2F127.0.0.1%3A3773&token=abcdefgh1234",
        #"{"type":"t3code-pair","url":"http://127.0.0.1:3773","token":"abcdefgh1234"}"#,
        "{not valid json}",
    ])
    func rejectsInvalidPairingInputs(raw: String) {
        #expect(RemotePairingLink.parse(raw) == nil)
    }

    @Test func pairingModelsRedactTokensInDescriptions() throws {
        let secret = "super_secret_relay_token_999"
        let link = try #require(RemotePairingLink.parse("http://127.0.0.1:3842/pair#token=\(secret)"))
        #expect(!String(describing: link).contains(secret))
        #expect(!String(reflecting: link).contains(secret))

        let pairReq = RemotePairRequest(token: secret, deviceName: "CarPlay")
        #expect(!String(describing: pairReq).contains(secret))
        #expect(!String(reflecting: pairReq).contains(secret))

        let pairResp = RemotePairResponse(bearerToken: secret, machineName: "Studio Mac")
        #expect(!String(describing: pairResp).contains(secret))
        #expect(!String(reflecting: pairResp).contains(secret))
    }

    @Test func protocolEnumsAndPayloadsEncodeWithExpectedWireValues() throws {
        #expect(RemoteCommandTarget.auto.rawValue == "auto")
        #expect(RemoteCommandTarget.mac.rawValue == "mac")
        #expect(RemoteCommandTarget.t3Code.rawValue == "t3_code")
        #expect(RemoteCommandTarget.allCases.count == 3)

        #expect(RemoteControlAction.stop.rawValue == "stop")
        #expect(RemoteControlAction.pause.rawValue == "pause")
        #expect(RemoteControlAction.resume.rawValue == "resume")
        #expect(RemoteControlAction.approve.rawValue == "approve")
        #expect(RemoteControlAction.decline.rawValue == "decline")
        #expect(RemoteControlAction.muteVoice.rawValue == "mute_voice")
        #expect(RemoteControlAction.allCases.count == 6)

        let command = RemoteCommandRequest(text: "run swift test", target: .t3Code)
        #expect(command.source == "carplay")
        let commandJSON = try parseJSONObject(try JSONEncoder().encode(command))
        #expect(commandJSON["text"] as? String == "run swift test")
        #expect(commandJSON["target"] as? String == "t3_code")
        #expect(commandJSON["source"] as? String == "carplay")

        let review = RemotePendingReview(summary: "Send email to Alex", app: "Mail", warning: "New recipient")
        #expect(review.isExplicit)
        let status = RemoteMacStatus(
            machineName: "Studio Mac",
            state: "reviewing",
            frontmostApp: "Mail",
            activeRequest: "Reply to Alex",
            lastReply: "Ready to send",
            pendingReview: review,
            updatedAt: Date(timeIntervalSince1970: 1_765_000_000),
            t3CodeConnected: true
        )
        let response = RemoteCommandResponse(accepted: true, reply: "Queued", status: status)
        let encoded = try JSONEncoder().encode(response)
        let decoded = try JSONDecoder().decode(RemoteCommandResponse.self, from: encoded)
        #expect(decoded == response)
    }
}

// MARK: - RemoteRelayClient Tests

@Suite struct RemoteRelayClientTests {
    private let baseURL = URL(string: "http://192.168.1.42:3842")!

    @Test func zeroArgInitCompilesWithDefaultTransport() {
        let client = RemoteRelayClient()
        _ = client
    }

    @Test func pairPostsTokenAndDeviceNameAndReturnsBearerAndMachineName() async throws {
        let transport = MockRemoteHTTPTransport { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.absoluteString == "http://192.168.1.42:3842/api/pair")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try parseJSONObject(request.httpBody)
            #expect(body["token"] as? String == "one_time_pair_code_123")
            #expect(body["deviceName"] as? String == "Siim's CarPlay")
            return (200, #"{"bearerToken":"durable_bearer_abc","machineName":"Siim's MacBook Pro"}"#)
        }

        let client = RemoteRelayClient(transport: transport)
        let link = RemotePairingLink(serverURL: baseURL, token: "one_time_pair_code_123", label: "Mac")
        let paired = try await client.pair(with: link, deviceName: "Siim's CarPlay")

        #expect(paired.serverURL.absoluteString == "http://192.168.1.42:3842")
        #expect(paired.bearerToken == "durable_bearer_abc")
        #expect(paired.machineName == "Siim's MacBook Pro")
        #expect(transport.requests.count == 1)
    }

    @Test func statusFetchesWithBearerHeaderAndDecodesFullPayload() async throws {
        let transport = MockRemoteHTTPTransport { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.absoluteString == "http://192.168.1.42:3842/api/status")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer bearer_status_1")
            return (
                200,
                """
                {
                  "machineName": "Studio Mac",
                  "state": "reviewing",
                  "frontmostApp": "Xcode",
                  "activeRequest": "Build and run tests",
                  "lastReply": "Waiting for approval",
                  "lastError": null,
                  "pendingReview": {
                    "summary": "Click Run in Xcode",
                    "app": "Xcode",
                    "warning": "Terminal action",
                    "isExplicit": true
                  },
                  "updatedAt": "2026-12-16T14:30:00.250Z",
                  "t3CodeConnected": true
                }
                """
            )
        }

        let client = RemoteRelayClient(transport: transport)
        let status = try await client.status(serverURL: baseURL, bearerToken: "bearer_status_1")

        #expect(status.machineName == "Studio Mac")
        #expect(status.state == "reviewing")
        #expect(status.frontmostApp == "Xcode")
        #expect(status.activeRequest == "Build and run tests")
        #expect(status.lastReply == "Waiting for approval")
        #expect(status.lastError == nil)
        #expect(status.pendingReview == RemotePendingReview(
            summary: "Click Run in Xcode",
            app: "Xcode",
            warning: "Terminal action",
            isExplicit: true
        ))
        #expect(status.t3CodeConnected)
    }

    @Test func statusDecodesStandardISO8601AndSwiftDefaultNumericDate() async throws {
        let isoTransport = MockRemoteHTTPTransport { _ in
            (200, #"{"machineName":"Mac A","state":"idle","updatedAt":"2026-12-16T14:30:00Z","t3CodeConnected":false}"#)
        }
        let isoStatus = try await RemoteRelayClient(transport: isoTransport)
            .status(serverURL: baseURL, bearerToken: "bearer_iso")
        #expect(isoStatus.machineName == "Mac A")

        let expectedDate = Date(timeIntervalSinceReferenceDate: 819_124_200)
        let encodedWithDefaultEncoder = try JSONEncoder().encode(
            RemoteMacStatus(machineName: "Mac B", state: "running", updatedAt: expectedDate, t3CodeConnected: true)
        )
        let numericTransport = MockRemoteHTTPTransport(dataHandler: { _ in (200, encodedWithDefaultEncoder) })
        let numericStatus = try await RemoteRelayClient(transport: numericTransport)
            .status(serverURL: baseURL, bearerToken: "bearer_num")
        #expect(numericStatus.machineName == "Mac B")
        #expect(numericStatus.updatedAt == expectedDate)
    }

    @Test func sendCommandPostsJSONWithBearerAndDecodesResponse() async throws {
        let transport = MockRemoteHTTPTransport { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.absoluteString == "http://192.168.1.42:3842/api/command")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer bearer_cmd_1")
            let body = try parseJSONObject(request.httpBody)
            #expect(body["text"] as? String == "tell t3 code to fix the build")
            #expect(body["target"] as? String == "t3_code")
            #expect(body["source"] as? String == "carplay")
            return (
                200,
                """
                {
                  "accepted": true,
                  "reply": "Sent to T3 Code thread skyclone.",
                  "status": {
                    "machineName": "Studio Mac",
                    "state": "running",
                    "activeRequest": "tell t3 code to fix the build",
                    "updatedAt": "2026-12-16T14:31:00Z",
                    "t3CodeConnected": true
                  }
                }
                """
            )
        }

        let client = RemoteRelayClient(transport: transport)
        let response = try await client.sendCommand(
            RemoteCommandRequest(text: "  tell t3 code to fix the build  ", target: .t3Code, source: "carplay"),
            serverURL: baseURL,
            bearerToken: "bearer_cmd_1"
        )

        #expect(response.accepted)
        #expect(response.reply == "Sent to T3 Code thread skyclone.")
        #expect(response.status.state == "running")
        #expect(response.status.t3CodeConnected)
    }

    @Test(arguments: RemoteControlAction.allCases)
    func sendControlPostsEachActionAndReturnsUpdatedStatus(action: RemoteControlAction) async throws {
        let transport = MockRemoteHTTPTransport { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.absoluteString == "http://192.168.1.42:3842/api/control")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer bearer_ctrl")
            let body = try parseJSONObject(request.httpBody)
            #expect(body["action"] as? String == action.rawValue)
            return (
                200,
                #"{"machineName":"Studio Mac","state":"idle","updatedAt":"2026-12-16T14:32:00Z","t3CodeConnected":false}"#
            )
        }

        let client = RemoteRelayClient(transport: transport)
        let status = try await client.sendControl(action, serverURL: baseURL, bearerToken: "bearer_ctrl")
        #expect(status.machineName == "Studio Mac")
        #expect(status.state == "idle")
    }

    @Test func anAnswerNamesTheCardAndTheMacsNoIsShownAsItSaidIt() async throws {
        let taken = MockRemoteHTTPTransport { request in
            let body = try parseJSONObject(request.httpBody)
            #expect(body["review"] as? String == "a1-7")
            return (200, #"{"machineName":"Mac","state":"acting","updatedAt":"2026-12-16T14:32:00Z","t3CodeConnected":false}"#)
        }
        _ = try await RemoteRelayClient(transport: taken)
            .sendControl(.approve, review: "a1-7", serverURL: baseURL, bearerToken: "bearer_ctrl")

        let refused = MockRemoteHTTPTransport { _ in (409, #"{"error":"Your Mac shows another card now."}"#) }
        await #expect(throws: SuperdiveError.refused("Your Mac shows another card now.")) {
            try await RemoteRelayClient(transport: refused)
                .sendControl(.approve, review: "a1-7", serverURL: baseURL, bearerToken: "bearer_ctrl")
        }
    }

    /// The Mac and the phone are updated at different times: neither side's older messages stop working.
    @Test func cardsAndAnswersWithoutANumberStillDecode() throws {
        let review = try JSONDecoder().decode(RemotePendingReview.self, from: Data(#"{"summary":"Send email"}"#.utf8))
        #expect(review == RemotePendingReview(summary: "Send email") && review.id == nil)
        let answer = try JSONDecoder().decode(RemoteControlRequest.self, from: Data(#"{"action":"decline"}"#.utf8))
        #expect(answer == RemoteControlRequest(action: .decline))
        #expect(try parseJSONObject(try JSONEncoder().encode(RemoteControlRequest(action: .pause))).count == 1)
        // An older phone app doesn't say how the answer was given, and an older Mac doesn't mind that this one does.
        #expect(answer.spoken == nil)
        let said = RemoteControlRequest(action: .approve, review: "a-1", spoken: true)
        #expect(try JSONDecoder().decode(RemoteControlRequest.self, from: JSONEncoder().encode(said)) == said)
    }

    @Test func healthChecksEndpointWithoutAuthAndHandlesHealthyAndUnhealthyResponses() async throws {
        let okTransport = MockRemoteHTTPTransport { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.absoluteString == "http://192.168.1.42:3842/api/health")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (200, #"{"ok":true}"#)
        }
        #expect(try await RemoteRelayClient(transport: okTransport).health(serverURL: baseURL))

        let explicitFalseTransport = MockRemoteHTTPTransport { _ in (200, #"{"ok":false}"#) }
        #expect(try await RemoteRelayClient(transport: explicitFalseTransport).health(serverURL: baseURL) == false)

        let unavailableTransport = MockRemoteHTTPTransport { _ in (503, #"{"error":"starting"}"#) }
        #expect(try await RemoteRelayClient(transport: unavailableTransport).health(serverURL: baseURL) == false)
    }

    @Test func errorHandlingFor401And403And500RedactsBearerAndPairingTokens() async {
        let pairSecret = "pair_secret_never_leak_777"
        let bearerSecret = "bearer_secret_never_leak_888"

        // 1. 401 on status never leaks bearer token.
        let status401 = MockRemoteHTTPTransport { _ in
            (401, #"{"error":"invalid token \#(bearerSecret) in Authorization: Bearer \#(bearerSecret)"}"#)
        }
        do {
            _ = try await RemoteRelayClient(transport: status401).status(serverURL: baseURL, bearerToken: bearerSecret)
            Issue.record("expected 401 error")
        } catch let error as SuperdiveError {
            #expect(error.description.lowercased().contains("unauthorized"))
            #expect(!error.description.contains(bearerSecret))
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        // 2. 403 on control surfaces sanitized policy detail while redacting bearer token.
        let control403 = MockRemoteHTTPTransport { _ in
            (403, #"{"error":"Remote approval disabled for Bearer \#(bearerSecret) (token=\#(bearerSecret))"}"#)
        }
        do {
            _ = try await RemoteRelayClient(transport: control403).sendControl(.approve, serverURL: baseURL, bearerToken: bearerSecret)
            Issue.record("expected 403 error")
        } catch let error as SuperdiveError {
            #expect(error.description.contains("Remote approval disabled"))
            #expect(!error.description.contains(bearerSecret))
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        // 3. 500 on sendCommand redacts echoed bearer token.
        let command500 = MockRemoteHTTPTransport { _ in
            (500, #"{"message":"Internal failure handling \#(bearerSecret) and Bearer another_secret_xyz"}"#)
        }
        do {
            _ = try await RemoteRelayClient(transport: command500).sendCommand(
                RemoteCommandRequest(text: "open Safari"),
                serverURL: baseURL,
                bearerToken: bearerSecret
            )
            Issue.record("expected 500 error")
        } catch let error as SuperdiveError {
            #expect(error.description.contains("500"))
            #expect(!error.description.contains(bearerSecret))
            #expect(!error.description.contains("another_secret_xyz"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        // 4. 500 on pair redacts echoed pairing token.
        let pair500 = MockRemoteHTTPTransport { _ in
            (500, #"{"error":"Could not validate pairing_token=\#(pairSecret) (\#(pairSecret))"}"#)
        }
        do {
            _ = try await RemoteRelayClient(transport: pair500).pair(
                with: RemotePairingLink(serverURL: baseURL, token: pairSecret)
            )
            Issue.record("expected 500 error")
        } catch let error as SuperdiveError {
            #expect(error.description.contains("500"))
            #expect(!error.description.contains(pairSecret))
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        // 5. 401 on pair never leaks pairing token.
        let pair401 = MockRemoteHTTPTransport { _ in
            (401, #"{"error":"rejected \#(pairSecret)"}"#)
        }
        do {
            _ = try await RemoteRelayClient(transport: pair401).pair(
                with: RemotePairingLink(serverURL: baseURL, token: pairSecret)
            )
            Issue.record("expected 401 error")
        } catch let error as SuperdiveError {
            #expect(!error.description.contains(pairSecret))
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        // 6. Transport-thrown error containing secret is also redacted.
        let transportFailure = MockRemoteHTTPTransport { _ -> (Int, String) in
            throw SuperdiveError.refused("Transport failed with \(bearerSecret)")
        }
        do {
            _ = try await RemoteRelayClient(transport: transportFailure).status(serverURL: baseURL, bearerToken: bearerSecret)
            Issue.record("expected transport failure")
        } catch let error as SuperdiveError {
            #expect(!error.description.contains(bearerSecret))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func handlesNetworkTimeoutAndInvalidJSONAndEmptyInputs() async {
        let timeoutTransport = MockRemoteHTTPTransport { _ -> (Int, String) in throw URLError(.timedOut) }
        await #expect(throws: SuperdiveError.timeout("Superdive Remote Relay")) {
            _ = try await RemoteRelayClient(transport: timeoutTransport).health(serverURL: baseURL)
        }

        let badJSONTransport = MockRemoteHTTPTransport { _ in (200, "not json") }
        do {
            _ = try await RemoteRelayClient(transport: badJSONTransport).status(serverURL: baseURL, bearerToken: "valid_tok")
            Issue.record("expected invalidOutput")
        } catch SuperdiveError.invalidOutput {
            // Expected.
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        let unusedTransport = MockRemoteHTTPTransport { _ in (200, "{}") }
        let client = RemoteRelayClient(transport: unusedTransport)
        do {
            _ = try await client.sendCommand(RemoteCommandRequest(text: "   "), serverURL: baseURL, bearerToken: "valid_tok")
            Issue.record("expected refused for empty command")
        } catch SuperdiveError.refused {
            // Expected.
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(unusedTransport.requests.isEmpty)
    }
}
