import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

@Suite struct RemoteRelayServerTests {
    private static let fixedDate = Date(timeIntervalSince1970: 1_765_895_675)

    private final class LockedBox<Value: Sendable>: Sendable {
        private let storage: Mutex<Value>

        init(_ initial: Value) {
            self.storage = Mutex(initial)
        }

        var value: Value {
            get { storage.withLock { $0 } }
            set { storage.withLock { $0 = newValue } }
        }

        func withLock<Result: Sendable>(_ body: (inout Value) -> Result) -> Result {
            storage.withLock { body(&$0) }
        }
    }

    // MARK: - Helpers

    private func makeHandlers(
        allowApproval: LockedBox<Bool> = LockedBox(true),
        recordedCommands: LockedBox<[RemoteCommandRequest]> = LockedBox([]),
        recordedActions: LockedBox<[RemoteControlRequest]> = LockedBox([]),
        refusal: SuperdiveError? = nil,
        status: RemoteMacStatus? = nil
    ) -> RemoteRelayHandlers {
        let baseStatus = status ?? RemoteMacStatus(
            machineName: "Studio Mac",
            state: "running",
            frontmostApp: "Xcode",
            activeRequest: "Run unit tests",
            lastReply: "Starting test suite",
            lastError: nil,
            pendingReview: RemotePendingReview(
                summary: "Send Slack message to #engineering",
                app: "Slack",
                warning: "Visible to 42 channel members",
                isExplicit: true
            ),
            updatedAt: Self.fixedDate,
            t3CodeConnected: true
        )

        return RemoteRelayHandlers(
            status: { baseStatus },
            command: { request in
                recordedCommands.withLock { $0.append(request) }
                var updated = baseStatus
                updated.activeRequest = request.text
                updated.lastReply = "Queued: \(request.text)"
                return RemoteCommandResponse(
                    accepted: true,
                    reply: "Queued: \(request.text)",
                    status: updated
                )
            },
            control: { request in
                recordedActions.withLock { $0.append(request) }
                if let refusal { throw refusal }
                var updated = baseStatus
                updated.state = "action:\(request.action.rawValue)"
                if request.action == .approve || request.action == .decline {
                    updated.pendingReview = nil
                }
                return updated
            },
            allowRemoteApproval: {
                allowApproval.value
            }
        )
    }

    // MARK: - HTTP Parser & Response Serializer

    @Test func httpParserParsesGETWithCaseInsensitiveHeadersAndQuery() throws {
        let raw = Data(
            (
                "GET /api/status?source=carplay HTTP/1.1\r\n" +
                "Host: 100.64.1.2:3842\r\n" +
                "AuThOrIzAtIoN: Bearer abc123token\r\n" +
                "X-Custom-Header:   Hello World  \r\n" +
                "\r\n"
            ).utf8
        )

        let outcome = RemoteHTTPParser.parse(raw)
        guard case .complete(let request) = outcome else {
            Issue.record("Expected complete GET request, got \(outcome)")
            return
        }

        #expect(request.method == "GET")
        #expect(request.path == "/api/status")
        #expect(request.rawTarget == "/api/status?source=carplay")
        #expect(request.httpVersion == "HTTP/1.1")
        #expect(request.header("Authorization") == "Bearer abc123token")
        #expect(request.header("AUTHORIZATION") == "Bearer abc123token")
        #expect(request.headers["authorization"] == "Bearer abc123token")
        #expect(request.header("x-custom-header") == "Hello World")
        #expect(request.body.isEmpty)
    }

    @Test func httpParserParsesPOSTWithJSONBodyAndIncrementalDelivery() throws {
        let payload = try RemoteRelayServer.makeJSONEncoder().encode(
            RemoteCommandRequest(text: "check build status", target: .t3Code, source: "carplay")
        )
        let headerString =
            "POST /api/command HTTP/1.1\r\n" +
            "Host: 127.0.0.1:3842\r\n" +
            "CONTENT-TYPE: application/json\r\n" +
            "Content-Length: \(payload.count)\r\n" +
            "\r\n"
        var fullData = Data(headerString.utf8)
        fullData.append(payload)

        // Partial headers -> incomplete.
        #expect(RemoteHTTPParser.parse(Data("POST /api/command HTTP/1.1\r\nHost: local".utf8)) == .incomplete)

        // Headers + partial body -> incomplete.
        let truncated = fullData.prefix(fullData.count - 4)
        #expect(RemoteHTTPParser.parse(Data(truncated)) == .incomplete)

        // Full request -> complete.
        let outcome = RemoteHTTPParser.parse(fullData)
        guard case .complete(let request) = outcome else {
            Issue.record("Expected complete POST request, got \(outcome)")
            return
        }

        #expect(request.method == "POST")
        #expect(request.path == "/api/command")
        #expect(request.header("content-type") == "application/json")
        #expect(request.body == payload)

        let decoded = try RemoteRelayServer.makeJSONDecoder().decode(RemoteCommandRequest.self, from: request.body)
        #expect(decoded == RemoteCommandRequest(text: "check build status", target: .t3Code, source: "carplay"))
    }

    @Test func httpParserRejectsBodiesOver64KiBAndAcceptsExact64KiB() {
        let exactLimit = RemoteHTTPParser.maxBodyBytes
        #expect(exactLimit == 65_536)

        // 64 KiB + 1 byte -> immediately rejected even before body finishes arriving.
        let oversizedHeaders = Data(
            (
                "POST /api/command HTTP/1.1\r\n" +
                "Host: localhost\r\n" +
                "Content-Length: \(exactLimit + 1)\r\n" +
                "\r\n"
            ).utf8
        )
        #expect(RemoteHTTPParser.parse(oversizedHeaders) == .invalid(.bodyTooLarge(limit: exactLimit)))

        // Exact 64 KiB body -> accepted.
        let exactBody = Data(repeating: 0x61, count: exactLimit)
        var exactRequest = Data(
            (
                "POST /api/command HTTP/1.1\r\n" +
                "Host: localhost\r\n" +
                "Content-Length: \(exactLimit)\r\n" +
                "\r\n"
            ).utf8
        )
        exactRequest.append(exactBody)

        let outcome = RemoteHTTPParser.parse(exactRequest)
        guard case .complete(let parsed) = outcome else {
            Issue.record("Expected exact 64 KiB body to parse cleanly, got \(outcome)")
            return
        }
        #expect(parsed.body.count == exactLimit)
    }

    @Test func httpParserRejectsMalformedLinesHeadersAndSmuggledContentLength() {
        #expect(
            RemoteHTTPParser.parse(Data("BADREQUEST\r\n\r\n".utf8))
                == .invalid(.malformedRequestLine)
        )
        #expect(
            RemoteHTTPParser.parse(Data("GET /api/health HTTP/1.1\r\nBrokenHeaderWithoutColon\r\n\r\n".utf8))
                == .invalid(.malformedHeader)
        )
        #expect(
            RemoteHTTPParser.parse(Data("POST /api/pair HTTP/1.1\r\nContent-Length: -5\r\n\r\n".utf8))
                == .invalid(.invalidContentLength)
        )
        #expect(
            RemoteHTTPParser.parse(Data("POST /api/pair HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 10\r\n\r\n".utf8))
                == .invalid(.invalidContentLength)
        )
        #expect(
            RemoteHTTPParser.parse(Data("POST /api/pair HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
                == .invalid(.unsupportedTransferEncoding)
        )
    }

    @Test func httpResponseSerializesStandardCodesWithConnectionClose() {
        let codes: [(Int, String)] = [
            (200, "200 OK"),
            (400, "400 Bad Request"),
            (401, "401 Unauthorized"),
            (403, "403 Forbidden"),
            (404, "404 Not Found"),
            (405, "405 Method Not Allowed"),
            (413, "413 Payload Too Large"),
        ]

        for (code, expectedStatus) in codes {
            let response = RemoteHTTPResponse.error("msg-\(code)", statusCode: code)
            let wire = String(decoding: response.serialize(), as: UTF8.self)
            #expect(wire.hasPrefix("HTTP/1.1 \(expectedStatus)\r\n"))
            #expect(wire.contains("Connection: close\r\n"))
            #expect(wire.contains("Content-Type: application/json; charset=utf-8\r\n"))
            #expect(wire.contains("Content-Length: \(response.body.count)\r\n"))
            #expect(wire.hasSuffix("\r\n\r\n{\"error\":\"msg-\(code)\"}"))
        }
    }

    // MARK: - Token Store & Constant-Time Comparison

    @Test func constantTimeEqualHandlesMatchesMismatchesLengthsAndUTF8() {
        #expect(RemoteRelayTokenStore.constantTimeEqual("", ""))
        #expect(RemoteRelayTokenStore.constantTimeEqual("secret-token-123", "secret-token-123"))
        #expect(!RemoteRelayTokenStore.constantTimeEqual("secret-token-123", "Xecret-token-123"))
        #expect(!RemoteRelayTokenStore.constantTimeEqual("secret-token-123", "secret-Xoken-123"))
        #expect(!RemoteRelayTokenStore.constantTimeEqual("secret-token-123", "secret-token-124"))
        #expect(!RemoteRelayTokenStore.constantTimeEqual("secret", "secret2"))
        #expect(!RemoteRelayTokenStore.constantTimeEqual("secret2", "secret"))
        #expect(!RemoteRelayTokenStore.constantTimeEqual("", "a"))
        #expect(RemoteRelayTokenStore.constantTimeEqual("äöü-🚗", "äöü-🚗"))
        #expect(!RemoteRelayTokenStore.constantTimeEqual("äöü-🚗", "äöü-🚙"))
    }

    @Test func secretTokenGenerationIsURLSafeAndUnique() {
        let tokenA = RemoteRelayTokenStore.generateSecretToken(byteCount: 32)
        let tokenB = RemoteRelayTokenStore.generateSecretToken(byteCount: 32)

        #expect(tokenA.count == 43)
        #expect(tokenB.count == 43)
        #expect(tokenA != tokenB)
        #expect(!tokenA.contains("+"))
        #expect(!tokenA.contains("/"))
        #expect(!tokenA.contains("="))
    }

    @Test func tokenStoreInMemoryManagesDevicesWithoutLeakingTokens() throws {
        let store = RemoteRelayTokenStore.inMemory()
        #expect(store.loadDevices().isEmpty)
        #expect(!store.contains(token: ""))
        #expect(!store.contains(token: "missing"))

        let token1 = RemoteRelayTokenStore.generateSecretToken()
        let token2 = RemoteRelayTokenStore.generateSecretToken()

        let dev1 = try store.addDevice(name: "Siim's iPhone", token: token1, pairedAt: Self.fixedDate)
        let dev2 = try store.addDevice(name: "CarPlay", token: token2, pairedAt: Self.fixedDate)

        #expect(store.loadDevices().count == 2)
        #expect(store.contains(token: token1))
        #expect(store.contains(token: token2))
        #expect(!store.contains(token: token1 + "x"))

        // Descriptions must never expose secrets.
        #expect(!store.description.contains(token1))
        #expect(!store.debugDescription.contains(token2))
        #expect(!dev1.description.contains(token1))
        #expect(!dev2.debugDescription.contains(token2))

        // Removing one device leaves the other intact.
        try store.remove(id: dev1.id)
        #expect(!store.contains(token: token1))
        #expect(store.contains(token: token2))
        #expect(store.loadDevices().map(\.id) == [dev2.id])

        // Revoking all clears everything.
        try store.revokeAll()
        #expect(store.loadDevices().isEmpty)
        #expect(!store.contains(token: token2))
    }

    // MARK: - Direct Server Route & Auth Tests

    @Test func healthAndRoutingStatusCodesWorkDirectly() async throws {
        let server = RemoteRelayServer(tokenStore: .inMemory(), handlers: makeHandlers())

        let health = await server.handleRequest(RemoteHTTPRequest(method: "GET", path: "/api/health"))
        #expect(health.statusCode == 200)
        #expect(String(decoding: health.body, as: UTF8.self) == "{\"ok\":true}")

        let wrongMethod = await server.handleRequest(RemoteHTTPRequest(method: "POST", path: "/api/health"))
        #expect(wrongMethod.statusCode == 405)
        #expect(wrongMethod.headers["Allow"] == "GET")

        let notFound = await server.handleRequest(RemoteHTTPRequest(method: "GET", path: "/api/unknown"))
        #expect(notFound.statusCode == 404)
    }

    @Test func pairingCodeIsSingleUseBurnedOnExchangeAndRejectsExpiredCodes() async throws {
        let clock = LockedBox<Date>(Self.fixedDate)
        let store = RemoteRelayTokenStore.inMemory()
        let server = RemoteRelayServer(
            tokenStore: store,
            handlers: makeHandlers(),
            machineNameProvider: { "Studio Mac" },
            now: { clock.value }
        )

        // Pairing before issuing a code fails with 401.
        let unissuedBody = try RemoteRelayServer.makeJSONEncoder().encode(
            RemotePairRequest(token: "anything", deviceName: "iPhone")
        )
        let unissuedResponse = await server.handleRequest(
            RemoteHTTPRequest(method: "POST", path: "/api/pair", body: unissuedBody)
        )
        #expect(unissuedResponse.statusCode == 401)

        // Issue a 10-minute code.
        let code = await server.issuePairingCode(ttl: 600)

        // Wrong code returns 401 without burning the real code.
        let wrongBody = try RemoteRelayServer.makeJSONEncoder().encode(
            RemotePairRequest(token: "wrong-code", deviceName: "Attacker")
        )
        let wrongResponse = await server.handleRequest(
            RemoteHTTPRequest(method: "POST", path: "/api/pair", body: wrongBody)
        )
        #expect(wrongResponse.statusCode == 401)
        #expect(store.loadDevices().isEmpty)

        // First valid exchange succeeds and burns the pairing code.
        let validBody = try RemoteRelayServer.makeJSONEncoder().encode(
            RemotePairRequest(token: code, deviceName: "Siim's CarPlay")
        )
        let firstResponse = await server.handleRequest(
            RemoteHTTPRequest(method: "POST", path: "/api/pair", body: validBody)
        )
        #expect(firstResponse.statusCode == 200)
        let pairPayload = try RemoteRelayServer.makeJSONDecoder().decode(
            RemotePairResponse.self,
            from: firstResponse.body
        )
        #expect(pairPayload.machineName == "Studio Mac")
        #expect(pairPayload.bearerToken.count == 43)
        #expect(store.contains(token: pairPayload.bearerToken))
        #expect(store.loadDevices().first?.deviceName == "Siim's CarPlay")

        // Second use of the exact same pairing code is rejected (burned!).
        let replayResponse = await server.handleRequest(
            RemoteHTTPRequest(method: "POST", path: "/api/pair", body: validBody)
        )
        #expect(replayResponse.statusCode == 401)
        #expect(store.loadDevices().count == 1)

        // Issue another code and advance clock past its TTL -> rejected as expired.
        let expiringCode = await server.issuePairingCode(ttl: 600)
        clock.value = Self.fixedDate.addingTimeInterval(601)

        let expiredBody = try RemoteRelayServer.makeJSONEncoder().encode(
            RemotePairRequest(token: expiringCode, deviceName: "Late iPhone")
        )
        let expiredResponse = await server.handleRequest(
            RemoteHTTPRequest(method: "POST", path: "/api/pair", body: expiredBody)
        )
        #expect(expiredResponse.statusCode == 401)
        #expect(store.loadDevices().count == 1)
    }

    @Test func authenticatedStatusCommandControlApprovalGateAndRevocation() async throws {
        let allowApproval = LockedBox(true)
        let commands = LockedBox<[RemoteCommandRequest]>([])
        let actions = LockedBox<[RemoteControlRequest]>([])
        let store = RemoteRelayTokenStore.inMemory()
        let server = RemoteRelayServer(
            tokenStore: store,
            handlers: makeHandlers(
                allowApproval: allowApproval,
                recordedCommands: commands,
                recordedActions: actions
            ),
            machineNameProvider: { "Studio Mac" }
        )

        // Unauthenticated requests are rejected with 401.
        #expect(await server.handleRequest(RemoteHTTPRequest(method: "GET", path: "/api/status")).statusCode == 401)
        #expect(await server.handleRequest(RemoteHTTPRequest(method: "POST", path: "/api/command")).statusCode == 401)
        #expect(await server.handleRequest(RemoteHTTPRequest(method: "POST", path: "/api/control")).statusCode == 401)

        // Pair a device to obtain a valid bearer token.
        let pairingCode = await server.issuePairingCode()
        let pairReq = try RemoteRelayServer.makeJSONEncoder().encode(
            RemotePairRequest(token: pairingCode, deviceName: "iPhone 16 Pro")
        )
        let pairRes = await server.handleRequest(RemoteHTTPRequest(method: "POST", path: "/api/pair", body: pairReq))
        #expect(pairRes.statusCode == 200)
        let bearer = try RemoteRelayServer.makeJSONDecoder().decode(RemotePairResponse.self, from: pairRes.body).bearerToken
        let authHeaders = ["Authorization": "Bearer \(bearer)"]

        // GET /api/status
        let statusRes = await server.handleRequest(
            RemoteHTTPRequest(method: "GET", path: "/api/status", headers: authHeaders)
        )
        #expect(statusRes.statusCode == 200)
        let status = try RemoteRelayServer.makeJSONDecoder().decode(RemoteMacStatus.self, from: statusRes.body)
        #expect(status.machineName == "Studio Mac")
        #expect(status.frontmostApp == "Xcode")
        #expect(status.t3CodeConnected == true)
        #expect(status.pendingReview?.summary == "Send Slack message to #engineering")

        // POST /api/command
        let commandPayload = RemoteCommandRequest(text: "open Linear and check sprint", target: .mac, source: "carplay")
        let commandBody = try RemoteRelayServer.makeJSONEncoder().encode(commandPayload)
        let commandRes = await server.handleRequest(
            RemoteHTTPRequest(method: "POST", path: "/api/command", headers: authHeaders, body: commandBody)
        )
        #expect(commandRes.statusCode == 200)
        let commandReply = try RemoteRelayServer.makeJSONDecoder().decode(RemoteCommandResponse.self, from: commandRes.body)
        #expect(commandReply.accepted)
        #expect(commandReply.reply == "Queued: open Linear and check sprint")
        #expect(commands.value == [commandPayload])

        // POST /api/control (.pause)
        let pauseBody = try RemoteRelayServer.makeJSONEncoder().encode(RemoteControlRequest(action: .pause))
        let pauseRes = await server.handleRequest(
            RemoteHTTPRequest(method: "POST", path: "/api/control", headers: authHeaders, body: pauseBody)
        )
        #expect(pauseRes.statusCode == 200)
        let pausedStatus = try RemoteRelayServer.makeJSONDecoder().decode(RemoteMacStatus.self, from: pauseRes.body)
        #expect(pausedStatus.state == "action:pause")

        // POST /api/control (.approve) while remote approval is DISABLED -> 403 and handler NOT invoked!
        allowApproval.value = false
        let approveBody = try RemoteRelayServer.makeJSONEncoder().encode(RemoteControlRequest(action: .approve, review: "a1-2"))
        let forbiddenApprove = await server.handleRequest(
            RemoteHTTPRequest(method: "POST", path: "/api/control", headers: authHeaders, body: approveBody)
        )
        #expect(forbiddenApprove.statusCode == 403)
        #expect(
            String(decoding: forbiddenApprove.body, as: UTF8.self)
                .contains("Approving from the phone is off. Turn it on in Superdive's Settings on your Mac")
        )
        #expect(actions.value == [RemoteControlRequest(action: .pause)])

        // POST /api/control (.approve) while remote approval is ENABLED -> 200 and handler invoked!
        allowApproval.value = true
        let allowedApprove = await server.handleRequest(
            RemoteHTTPRequest(method: "POST", path: "/api/control", headers: authHeaders, body: approveBody)
        )
        #expect(allowedApprove.statusCode == 200)
        let approvedStatus = try RemoteRelayServer.makeJSONDecoder().decode(RemoteMacStatus.self, from: allowedApprove.body)
        #expect(approvedStatus.state == "action:approve")
        #expect(approvedStatus.pendingReview == nil)
        #expect(actions.value == [RemoteControlRequest(action: .pause), RemoteControlRequest(action: .approve, review: "a1-2")])

        // Revoke all paired tokens -> previously valid token is immediately rejected with 401!
        try store.revokeAll()
        #expect(
            await server.handleRequest(
                RemoteHTTPRequest(method: "GET", path: "/api/status", headers: authHeaders)
            ).statusCode == 401
        )
        #expect(
            await server.handleRequest(
                RemoteHTTPRequest(method: "POST", path: "/api/command", headers: authHeaders, body: commandBody)
            ).statusCode == 401
        )
        #expect(
            await server.handleRequest(
                RemoteHTTPRequest(method: "POST", path: "/api/control", headers: authHeaders, body: pauseBody)
            ).statusCode == 401
        )
    }

    /// The phone says "Approved" after any status it gets back, so an answer the Mac didn't take is never one.
    @Test func anAnswerTheMacDoesNotTakeComesBackAsAConflictInItsOwnWords() async throws {
        let actions = LockedBox<[RemoteControlRequest]>([])
        let store = RemoteRelayTokenStore.inMemory()
        let server = RemoteRelayServer(
            tokenStore: store,
            handlers: makeHandlers(recordedActions: actions, refusal: .refused("Your Mac shows another card now.")),
            machineNameProvider: { "Studio Mac" }
        )
        let pairRes = await server.handleRequest(RemoteHTTPRequest(
            method: "POST", path: "/api/pair",
            body: try RemoteRelayServer.makeJSONEncoder().encode(
                RemotePairRequest(token: await server.issuePairingCode(), deviceName: "iPhone"))
        ))
        let bearer = try RemoteRelayServer.makeJSONDecoder().decode(RemotePairResponse.self, from: pairRes.body).bearerToken
        let response = await server.handleRequest(RemoteHTTPRequest(
            method: "POST", path: "/api/control", headers: ["Authorization": "Bearer \(bearer)"],
            body: Data(#"{"action":"approve","review":"a1-2"}"#.utf8)
        ))
        #expect(response.statusCode == 409 && response.reasonPhrase == "Conflict")
        #expect(String(decoding: response.body, as: UTF8.self).contains("Your Mac shows another card now."))
        #expect(actions.value == [RemoteControlRequest(action: .approve, review: "a1-2")])
    }

    // MARK: - Live Loopback Socket Integration (NWListener + RemoteRelayClient)

    @Test func liveLoopbackServerWorksEndToEndWithRemoteRelayClient() async throws {
        let allowApproval = LockedBox(false)
        let store = RemoteRelayTokenStore.inMemory()
        let server = RemoteRelayServer(tokenStore: store, machineNameProvider: { "Loopback Mac" })

        // Strictly off until start() is called.
        #expect(await server.isRunning == false)
        #expect(await server.listeningPort == nil)

        let boundPort = try await server.start(port: 0, handlers: makeHandlers(allowApproval: allowApproval))
        #expect(boundPort > 0)
        #expect(await server.isRunning == true)
        #expect(await server.listeningPort == boundPort)

        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let client = RemoteRelayClient(transport: URLSessionRemoteHTTPTransport(session: session))
        let baseURL = try #require(URL(string: "http://127.0.0.1:\(boundPort)"))

        do {
            // 1. Health check.
            let healthy = try await client.health(serverURL: baseURL)
            #expect(healthy)

            // 2. Single-use pairing.
            let code = await server.issuePairingCode()
            let link = RemotePairingLink(serverURL: baseURL, token: code, label: "Loopback Mac")
            let paired = try await client.pair(with: link, deviceName: "Test CarPlay")
            #expect(paired.machineName == "Loopback Mac")
            #expect(!paired.bearerToken.isEmpty)

            // Reusing the same link fails.
            await #expect(throws: SuperdiveError.self) {
                _ = try await client.pair(with: link, deviceName: "Replay")
            }

            // 3. Authenticated status.
            let status = try await client.status(serverURL: baseURL, bearerToken: paired.bearerToken)
            #expect(status.machineName == "Studio Mac")
            #expect(status.frontmostApp == "Xcode")

            // 4. Authenticated command.
            let commandReply = try await client.sendCommand(
                RemoteCommandRequest(text: "summarize latest PR", target: .t3Code, source: "carplay"),
                serverURL: baseURL,
                bearerToken: paired.bearerToken
            )
            #expect(commandReply.accepted)
            #expect(commandReply.reply == "Queued: summarize latest PR")

            // 5. Approval denied with 403 when disabled, then allowed when enabled.
            await #expect(throws: SuperdiveError.self) {
                _ = try await client.sendControl(.approve, serverURL: baseURL, bearerToken: paired.bearerToken)
            }
            allowApproval.value = true
            let approved = try await client.sendControl(.approve, serverURL: baseURL, bearerToken: paired.bearerToken)
            #expect(approved.state == "action:approve")

            // 6. Revocation takes effect immediately over live sockets.
            try store.revokeAll()
            await #expect(throws: SuperdiveError.self) {
                _ = try await client.status(serverURL: baseURL, bearerToken: paired.bearerToken)
            }
        } catch {
            await server.stop()
            throw error
        }

        await server.stop()
        #expect(await server.isRunning == false)
        #expect(await server.listeningPort == nil)
    }

    // MARK: - Local Network Address Selection

    @Test func localNetworkAddressPrefersTailscaleOverLANAndHostName() {
        #expect(LocalNetworkAddress.isTailscaleIPv4("100.64.0.1"))
        #expect(LocalNetworkAddress.isTailscaleIPv4("100.127.255.254"))
        #expect(!LocalNetworkAddress.isTailscaleIPv4("100.63.255.255"))
        #expect(!LocalNetworkAddress.isTailscaleIPv4("100.128.0.1"))
        #expect(!LocalNetworkAddress.isTailscaleIPv4("192.168.1.42"))

        let withTailscale = [
            LocalNetworkAddress.NetworkInterfaceAddress(name: "en0", ipv4: "192.168.1.25"),
            LocalNetworkAddress.NetworkInterfaceAddress(name: "utun3", ipv4: "100.92.14.88"),
        ]
        #expect(LocalNetworkAddress.tailscaleIP(in: withTailscale) == "100.92.14.88")
        #expect(LocalNetworkAddress.lanIP(in: withTailscale) == "192.168.1.25")
        #expect(LocalNetworkAddress.bestReachableHost(in: withTailscale, fallbackHostName: "mac.local") == "100.92.14.88")
        #expect(LocalNetworkAddress.resolvedHost(in: withTailscale).kind == .tailscale)

        // Tailscale range on non-utun interface is not treated as Tailscale.
        let nonUtunCGNAT = [
            LocalNetworkAddress.NetworkInterfaceAddress(name: "en1", ipv4: "100.64.10.2"),
            LocalNetworkAddress.NetworkInterfaceAddress(name: "en0", ipv4: "192.168.1.50"),
        ]
        #expect(LocalNetworkAddress.tailscaleIP(in: nonUtunCGNAT) == nil)
        #expect(LocalNetworkAddress.lanIP(in: nonUtunCGNAT) == "192.168.1.50")
        #expect(LocalNetworkAddress.bestReachableHost(in: nonUtunCGNAT, fallbackHostName: "mac.local") == "192.168.1.50")
        #expect(LocalNetworkAddress.resolvedHost(in: nonUtunCGNAT).kind == .localWiFi)

        // Falls back to en1 if en0 is absent, and to hostName if neither exists.
        let onlyEn1 = [LocalNetworkAddress.NetworkInterfaceAddress(name: "en1", ipv4: "10.0.0.12")]
        #expect(LocalNetworkAddress.bestReachableHost(in: onlyEn1, fallbackHostName: "mac.local") == "10.0.0.12")
        #expect(LocalNetworkAddress.bestReachableHost(in: [], fallbackHostName: "studio.local") == "studio.local")
        #expect(LocalNetworkAddress.resolvedHost(in: [], fallbackHostName: "studio.local").kind == .hostName)
    }

    // MARK: - QR Code Generator -> Scanner Exact Round-Trip

    @Test func qrCodeGeneratorRoundTripsExactlyThroughQRCodeScanner() throws {
        #expect(QRCodeGenerator.qrImage(for: "") == nil)
        #expect(QRCodeGenerator.qrImage(for: "hello", size: 0) == nil)
        #expect(QRCodeGenerator.qrImage(for: "hello", size: -100) == nil)

        let token = RemoteRelayTokenStore.generateSecretToken(byteCount: 32)
        let serverURL = try #require(URL(string: "http://100.92.14.88:3842"))
        let link = RemotePairingLink(serverURL: serverURL, token: token, label: "Studio Mac")
        let payload = link.qrPayloadString

        let cgImage = try #require(QRCodeGenerator.qrImage(for: payload, size: 240))
        #expect(cgImage.width == 240)
        #expect(cgImage.height == 240)

        let decodedPayloads = try QRCodeScanner.decodeQRPayloads(from: cgImage)
        #expect(decodedPayloads == [payload])

        let parsed = try #require(RemotePairingLink.parse(decodedPayloads[0]))
        #expect(parsed == link)
    }
}
