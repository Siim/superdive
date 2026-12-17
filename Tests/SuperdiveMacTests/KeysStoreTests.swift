import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

private final class MemorySecrets: SecretStore {
    private let items = Mutex<[String: String]>([:])
    private let failure: KeychainError?

    init(_ items: [String: String] = [:], failure: KeychainError? = nil) {
        self.items.withLock { $0 = items }
        self.failure = failure
    }

    var all: [String: String] { items.withLock { $0 } }

    func read(account: String) throws -> String? {
        if let failure { throw failure }
        return items.withLock { $0[account] }
    }

    func write(_ secret: String, account: String) throws {
        if let failure { throw failure }
        items.withLock { $0[account] = secret }
    }

    func delete(account: String) throws {
        if let failure { throw failure }
        _ = items.withLock { $0.removeValue(forKey: account) }
    }
}

private final class RecordingTransport: KeyTestTransport {
    private let requests = Mutex<[URLRequest]>([])
    private let answer: @Sendable (URLRequest) throws -> (Int, String)

    init(_ answer: @escaping @Sendable (URLRequest) throws -> (Int, String)) {
        self.answer = answer
    }

    var seen: [URLRequest] { requests.withLock { $0 } }

    func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.withLock { $0.append(request) }
        let (status, body) = try answer(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

/// A temporary dev.env, removed when the test ends.
private struct DevFile: ~Copyable {
    let url: URL

    init(_ text: String) throws {
        url = FileManager.default.temporaryDirectory.appending(path: "superdive-keys-\(UUID().uuidString).env")
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

@Suite struct KeysStoreTests {
    private func store(secrets: MemorySecrets = MemorySecrets(), env: [String: String] = [:], devFiles: [URL] = [],
                       transport: RecordingTransport = RecordingTransport { _ in (200, "[]") }) -> KeyStore {
        KeyStore(secrets: secrets, environment: env, devFiles: devFiles, transport: transport)
    }

    @Test func keychainWinsOverEnvironmentAndDevFile() throws {
        let file = try DevFile("JEV_API_KEY=file-jev\nELEVENLABS_API_KEY=file-el\n")
        let keys = store(secrets: MemorySecrets(["jev": "chain-jev", "elevenlabs": "chain-el"]),
                         env: ["JEV_API_KEY": "env-jev", "ELEVENLABS_API_KEY": "env-el"], devFiles: [file.url])
        #expect(keys.resolve(.jev) == ResolvedKey(value: "chain-jev", source: .keychain))
        #expect(keys.resolve(.elevenLabs) == ResolvedKey(value: "chain-el", source: .keychain))
    }

    @Test func environmentWinsOverDevFile() throws {
        let file = try DevFile("JEV_API_KEY=file-jev\nELEVENLABS_API_KEY=file-el\n")
        let keys = store(env: ["TYPESAFE_API_KEY": "env-typesafe", "ELEVENLABS_API_KEY": " env-el \n"], devFiles: [file.url])
        #expect(keys.resolve(.jev) == ResolvedKey(value: "env-typesafe", source: .environment(variable: "TYPESAFE_API_KEY")))
        #expect(keys.resolve(.elevenLabs) == ResolvedKey(value: "env-el", source: .environment(variable: "ELEVENLABS_API_KEY")))
    }

    @Test func jevVariableWinsOverTypeSafeVariable() {
        let keys = store(env: ["TYPESAFE_API_KEY": "typesafe", "JEV_API_KEY": "jev"])
        #expect(keys.key(.jev) == "jev")
    }

    @Test func devFileIsTheLastResort() throws {
        let file = try DevFile("""
        # Superdive developer keys
        export JEV_API_KEY="file-jev"

        ELEVENLABS_API_KEY = 'file-el'
        UNRELATED=1
        """)
        let keys = store(env: ["JEV_API_KEY": "   ", "PATH": "/usr/bin"], devFiles: [file.url])
        #expect(keys.resolve(.jev) == ResolvedKey(value: "file-jev", source: .devFile(variable: "JEV_API_KEY")))
        #expect(keys.resolve(.elevenLabs) == ResolvedKey(value: "file-el", source: .devFile(variable: "ELEVENLABS_API_KEY")))
    }

    @Test func newDevFileWinsOverTheOldOne() throws {
        let new = try DevFile("JEV_API_KEY=new-jev\n")
        let old = try DevFile("JEV_API_KEY=old-jev\nELEVENLABS_API_KEY=old-el\n")
        let keys = store(devFiles: [new.url, old.url, URL(fileURLWithPath: "/nonexistent/dev.env")])
        #expect(keys.key(.jev) == "new-jev")
        // A key only the old file has is still found, so existing setups keep working.
        #expect(keys.resolve(.elevenLabs) == ResolvedKey(value: "old-el", source: .devFile(variable: "ELEVENLABS_API_KEY")))
    }

    /// The Keychain fallback, without the Keychain: what each service gives decides, in order.
    @Test func anUnreadableOrBlankNewItemDoesntHideTheOldOne() throws {
        struct Denied: Error, Equatable {}
        let services = [KeyStore.service, KeyStore.legacyService]
        func read(_ items: [String: Result<String?, Denied>]) throws -> String? {
            try KeychainSecretStore.firstSecret(in: services) { try items[$0]?.get() ?? nil }
        }
        // Access to the item the app saved was denied (or no prompt could show): the CLI's old item still works.
        #expect(try read([KeyStore.service: .failure(Denied()), KeyStore.legacyService: .success("old-key")]) == "old-key")
        // A blank item under the new service doesn't hide a real one under the old.
        #expect(try read([KeyStore.service: .success(" \n"), KeyStore.legacyService: .success("old-key")]) == "old-key")
        #expect(try read([KeyStore.service: .success("new-key"), KeyStore.legacyService: .success("old-key")]) == "new-key")
        #expect(try read([:]) == nil)
        // Nothing readable anywhere: the first error is the answer.
        #expect(throws: Denied.self) {
            try read([KeyStore.service: .failure(Denied()), KeyStore.legacyService: .success(nil)])
        }
    }

    @Test func sharedLocationsUseTheSuperdiveNames() {
        #expect(KeyStore.service == "com.haugas.superdive")
        #expect(KeyStore.legacyService == "com.haugas.skyclone")
        #expect(KeyStore.defaultDevFile.path.hasSuffix("/.config/superdive/dev.env"))
        #expect(KeyStore.legacyDevFile.path.hasSuffix("/.config/skyclone/dev.env"))
        #expect(KeychainSecretStore().service == KeyStore.service)
    }

    /// Existing setups keep working only while the default store reads the old Keychain service and both dev files.
    @Test func theDefaultStoreReadsTheOldLocationsToo() throws {
        let keys = KeyStore()
        let keychain = try #require(keys.secrets as? KeychainSecretStore)
        #expect(keychain.service == KeyStore.service)
        #expect(keychain.readFallbacks == [KeyStore.legacyService])
        #expect(keys.devFiles == [KeyStore.defaultDevFile, KeyStore.legacyDevFile])
    }

    /// A throwaway service pair, so the user's own Keychain items are never touched.
    @Test func keychainReadsTheOldService() throws {
        let suffix = UUID().uuidString
        let account = KeyKind.jev.account
        let old = KeychainSecretStore(service: "com.haugas.skyclone.tests.\(suffix)")
        let new = KeychainSecretStore(service: "com.haugas.superdive.tests.\(suffix)", readFallbacks: [old.service])
        defer {
            try? old.delete(account: account)
            try? new.delete(account: account)
        }
        try old.write("dummy-old", account: account)
        let keys = KeyStore(secrets: new, environment: [:], devFiles: [])
        #expect(keys.resolve(.jev) == ResolvedKey(value: "dummy-old", source: .keychain))
        try keys.save("dummy-new", for: .jev)
        #expect(keys.key(.jev) == "dummy-new")
        #expect(try old.read(account: account) == "dummy-old", "saving writes only the new service")
        try keys.delete(.jev)
        #expect(keys.key(.jev) == nil)
        #expect(try old.read(account: account) == nil, "deleting also removes the old-service copy")
    }

    @Test func emptyOrUnreadableKeychainFallsThrough() {
        let keys = store(secrets: MemorySecrets(["jev": "  "]), env: ["JEV_API_KEY": "env-jev"])
        #expect(keys.key(.jev) == "env-jev")
        let locked = store(secrets: MemorySecrets(failure: KeychainError(status: errSecInteractionNotAllowed)),
                           env: ["ELEVENLABS_API_KEY": "env-el"])
        #expect(locked.key(.elevenLabs) == "env-el")
    }

    @Test func missingKeyThrowsWithTheServiceName() {
        let keys = store(devFiles: [URL(fileURLWithPath: "/nonexistent/superdive/dev.env")])
        #expect(keys.resolve(.jev) == nil)
        #expect(throws: SuperdiveError.missingKey("ElevenLabs")) { try keys.require(.elevenLabs) }
        #expect(throws: SuperdiveError.missingKey("Jev")) { try keys.require(.jev) }
    }

    @Test func saveAndDeleteUseTheKeychainAccounts() throws {
        let secrets = MemorySecrets()
        let keys = store(secrets: secrets, env: ["JEV_API_KEY": "env-jev"])
        try keys.save("  saved-jev\n", for: .jev)
        try keys.save("saved-el", for: .elevenLabs)
        #expect(secrets.all == ["jev": "saved-jev", "elevenlabs": "saved-el"])
        #expect(keys.resolve(.jev)?.source == .keychain)

        try keys.delete(.jev)
        #expect(secrets.all == ["elevenlabs": "saved-el"])
        #expect(keys.resolve(.jev)?.source == .environment(variable: "JEV_API_KEY"))

        try keys.save("   ", for: .elevenLabs)
        #expect(secrets.all.isEmpty)
        try keys.delete(.elevenLabs) // deleting nothing is fine
    }

    @Test func keychainFailuresSurface() {
        let keys = store(secrets: MemorySecrets(failure: KeychainError(status: errSecAuthFailed)))
        #expect(throws: KeychainError(status: errSecAuthFailed)) { try keys.save("k", for: .jev) }
    }

    @Test func resolvedKeyNeverPrintsTheKey() {
        let key = ResolvedKey(value: "sk-secret-value", source: .keychain)
        #expect(!String(describing: key).contains("secret"))
        #expect(!String(reflecting: key).contains("secret"))
        #expect(!"\(key)".contains("secret"))
    }

    @Test func parsesDevFileLines() {
        let values = KeyStore.parseDevFile("A=1\r\n#B=2\n  export C = \"three\"  \nD\nE==x\n=nameless\nF='\n")
        #expect(values == ["A": "1", "C": "three", "E": "=x", "F": "'"])
    }

    // MARK: Key tests

    @Test func testsJevWithABearerToken() async throws {
        let transport = RecordingTransport { _ in (200, #"{"data":[]}"#) }
        let check = await store(transport: transport).testJev(" jev-key ")
        #expect(check.isValid)
        #expect(check.message == "Jev key works.")
        let request = try #require(transport.seen.first)
        #expect(request.url?.absoluteString == "https://api.typesafe.ai/v1/models")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer jev-key")
        #expect(request.value(forHTTPHeaderField: "xi-api-key") == nil)
    }

    @Test func testsElevenLabsWithItsHeader() async throws {
        let transport = RecordingTransport { _ in (200, #"[{"model_id":"scribe_v3_live"}]"#) }
        let check = await store(transport: transport).testElevenLabs("el-key")
        #expect(check == KeyCheck(.valid, kind: .elevenLabs))
        let request = try #require(transport.seen.first)
        #expect(request.url?.absoluteString == "https://api.elevenlabs.io/v1/models")
        #expect(request.value(forHTTPHeaderField: "xi-api-key") == "el-key")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test(arguments: [
        (401, #"{"detail":{"status":"invalid_api_key"}}"#, KeyCheck.Status.rejected),
        (403, "", .rejected),
        (401, #"{"detail":{"status":"missing_permissions","message":"needs models_read"}}"#, .missingPermission),
        (429, "", .rateLimited),
        (500, "", .failed(status: 500)),
    ])
    func mapsStatusCodes(status: Int, body: String, expected: KeyCheck.Status) async {
        let keys = store(transport: RecordingTransport { _ in (status, body) })
        #expect(await keys.testElevenLabs("k").status == expected)
        #expect(await keys.testJev("k").status == expected)
        #expect(await keys.testGroq("k").status == expected)
    }

    @Test func groqKeyTestHitsGroqModelsEndpointWithBearerAuth() async {
        let transport = RecordingTransport { _ in (200, "{\"data\":[]}") }
        let keys = store(transport: transport)
        let check = await keys.test(.groq, key: "gsk-test-token")
        #expect(check.isValid)
        #expect(check.message == "Groq key works.")
        #expect(transport.seen.first?.url?.absoluteString == "https://api.groq.com/openai/v1/models")
        #expect(transport.seen.first?.value(forHTTPHeaderField: "Authorization") == "Bearer gsk-test-token")
        #expect(KeyKind.groq.variableNames == ["GROQ_API_KEY"])
    }

    @Test func reportsNetworkFailuresAndEmptyKeys() async {
        let offline = store(transport: RecordingTransport { _ in throw URLError(.notConnectedToInternet) })
        let check = await offline.testElevenLabs("k")
        #expect(check.status == .unreachable)
        #expect(check.message == "Can't reach api.elevenlabs.io. Check your internet connection.")

        let transport = RecordingTransport { _ in (200, "") }
        #expect(await store(transport: transport).test(.jev, key: "  ").status == .empty)
        #expect(transport.seen.isEmpty)
    }

    @Test func messagesNeverContainTheKey() async {
        for status in [200, 401, 429, 503] {
            let keys = store(transport: RecordingTransport { _ in (status, "body sk-live-123") })
            for kind in KeyKind.allCases {
                #expect(!(await keys.test(kind, key: "sk-live-123")).message.contains("sk-live"))
            }
        }
    }
}
