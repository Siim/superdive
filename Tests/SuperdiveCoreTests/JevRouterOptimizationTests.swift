import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct JevRouterOptimizationTests {
    /// Realistic 150-app catalog with running apps first and target apps buried near the end.
    private func largeCatalog() -> [String] {
        var apps = [
            "Safari", "Mail", "Messages", "Notes", "Finder",
            "Calendar", "Slack", "Terminal", "Music", "Preview",
        ]
        for index in 0..<130 {
            apps.append(String(format: "Installed App %03d", index))
        }
        apps.append(contentsOf: [
            "Xcode",
            "My Code",
            "Visual Studio Code",
            "1Password",
            "Ghostty",
            "Spotify",
            "Firefox (Beta)",
            "Final Cut Pro",
            "OBS Studio",
            "T3 Code (Nightly)",
        ])
        return apps
    }

    // MARK: - Shortlisting & capping

    @Test(arguments: [
        "open T3 Code",
        "open T 3 code",
        "open T three code",
        "open tree code",
        "open tea three code",
        "open T3",
        "switch to T3 Code",
    ])
    func shortlistingKeepsT3CodeNightlyFirstAmong150Apps(request: String) {
        let catalog = largeCatalog()
        #expect(catalog.count == 150)

        let shortlisted = JevReflexes.shortlistApps(for: request, apps: catalog)
        #expect(shortlisted.count == JevReflexes.routerMaxApps)
        #expect(shortlisted.first == "T3 Code (Nightly)", "request: \(request)")
        // Leading running apps remain in the shortlist after matched apps.
        #expect(shortlisted.contains("Safari"))
        #expect(shortlisted.contains("Mail"))
        // Deduplicated and bounded.
        #expect(Set(shortlisted).count == shortlisted.count)
    }

    @Test func shortlistingMatchesInitialsSpokenDigitsAndTyposInLargeCatalog() {
        let catalog = largeCatalog()

        let vsCode = JevReflexes.shortlistApps(for: "open VS Code", apps: catalog)
        #expect(vsCode.count == JevReflexes.routerMaxApps)
        #expect(vsCode.first == "Visual Studio Code")

        let vsc = JevReflexes.shortlistApps(for: "switch to VSC", apps: catalog)
        #expect(vsc.first == "Visual Studio Code")

        let onePassword = JevReflexes.shortlistApps(for: "open one password", apps: catalog)
        #expect(onePassword.first == "1Password")

        let ghostty = JevReflexes.shortlistApps(for: "open ghosty", apps: catalog)
        #expect(ghostty.first == "Ghostty")
    }

    @Test func shortlistingPreservesLeadingRunningAppsForNonAppCommands() {
        let catalog = largeCatalog()
        let shortlisted = JevReflexes.shortlistApps(for: "click the Send button", apps: catalog)
        #expect(shortlisted.count == JevReflexes.routerMaxApps)
        #expect(Array(shortlisted.prefix(10)) == Array(catalog.prefix(10)))
    }

    @Test func shortlistingPreservesCatalogFloorWhenManyAppsMatchBroadQuery() {
        var catalog = ["Safari", "Mail", "Messages", "Notes", "Finder", "Terminal", "Slack", "Calendar"]
        catalog += (0..<60).map { "Studio App \($0)" }
        let shortlisted = JevReflexes.shortlistApps(for: "open Studio", apps: catalog)
        #expect(shortlisted.count == JevReflexes.routerMaxApps)
        // Leading running apps are not completely crowded out by 60 lexical matches.
        #expect(shortlisted.contains("Safari"))
        #expect(shortlisted.contains("Mail"))
    }

    @Test func smallCatalogPreservesExactOrderWithoutShortlisting() {
        let catalog = ["Google Chrome", "Safari", "Mail"]
        let shortlisted = JevReflexes.shortlistApps(for: "open Safari", apps: catalog)
        #expect(shortlisted == catalog)
    }

    // MARK: - Parenthetical spoken alias hints

    @Test func appOptionsAddSpokenAliasHintWhileKeepingExactLabel() {
        let options = JevReflexes.appOptions(["Safari", "T3 Code (Nightly)", "Firefox (Beta)"])
        #expect(options == [
            JevOption("Safari", "Safari"),
            JevOption("T3 Code (Nightly)", "T3 Code (Nightly) (also called T3 Code)"),
            JevOption("Firefox (Beta)", "Firefox (Beta) (also called Firefox)"),
        ])
    }

    @Test func appOptionsSkipAliasHintWhenBareAppAlreadyExists() {
        let options = JevReflexes.appOptions(["T3 Code", "T3 Code (Nightly)"])
        #expect(options == [
            JevOption("T3 Code", "T3 Code"),
            JevOption("T3 Code (Nightly)", "T3 Code (Nightly)"),
        ])
    }

    @Test(arguments: ["Safari", "(Nightly)", "Foo ()", "none (Beta)", "Foo (a) b", "Foo (Bar"])
    func spokenAppAliasRejectsNonSuffixParentheticals(name: String) {
        #expect(JevReflexes.spokenAppAlias(for: name) == nil)
    }

    // MARK: - Wire integration & backwards compatibility

    @Test func routeUsesShortlistAndAliasHintOverWireForLargeCatalog() async throws {
        let catalog = largeCatalog()
        let reply = """
        {"model":"jev-1.14.0","answers":{
          "intent":{"type":"choice","choice":"open_app","confidence":0.97,"probabilities":{"open_app":0.97,"task":0.02,"answer":0.01}},
          "single":{"type":"noul","noul":0.98},
          "complexity":{"type":"choice","choice":"trivial","confidence":0.95,"probabilities":{"trivial":0.95}},
          "app":{"type":"choice","choice":"T3 Code (Nightly)","confidence":0.96,"probabilities":{"T3 Code (Nightly)":0.96,"none":0.04}},
          "app_reversed":{"type":"choice","choice":"T3 Code (Nightly)","confidence":0.94,"probabilities":{"T3 Code (Nightly)":0.94,"none":0.06}},
          "direction":{"type":"choice","choice":"none","confidence":1.0,"probabilities":{"none":1.0}},
          "keys":{"type":"choice","choice":"none","confidence":1.0,"probabilities":{"none":1.0}}
        },"usage":{"input_tokens":1400,"output_tokens":600}}
        """
        let transport = FakeTransport(body: reply)
        let route = try await JevReflexes(client: makeClient(transport)).route("open T3 Code", apps: catalog)

        #expect(route.intent == .openApp)
        #expect(route.app == "T3 Code (Nightly)")
        #expect(route.appProbability == 0.94)

        let request = try #require(transport.requests.first)
        let json = try #require(requestJSON(request))
        #expect(json.contains(#""T3 Code (Nightly)":"T3 Code (Nightly) (also called T3 Code)""#))

        let questions = JevReflexes.routeQuestions(for: "open T3 Code", apps: catalog)
        guard case .choice(_, let forward)? = questions.first(where: { $0.name == "app" })?.question,
              case .choice(_, let backward)? = questions.first(where: { $0.name == "app_reversed" })?.question else {
            Issue.record("missing app questions")
            return
        }
        #expect(forward.count == JevReflexes.routerMaxApps + 1)
        #expect(backward.count == JevReflexes.routerMaxApps + 1)
        #expect(forward.first == JevOption("T3 Code (Nightly)", "T3 Code (Nightly) (also called T3 Code)"))
        #expect(forward.last?.label == "none")
        #expect(backward.first?.label == "none")
        #expect(backward.last == forward.first)

        // Compare payload size against an unshortlisted 150-app routeQuestions(apps:).
        let unshortlisted = JevReflexes.routeQuestions(apps: catalog)
        let fullClient = makeClient(FakeTransport(body: reply))
        let fullReq = try fullClient.makeRequest(state: ["request": "open T3 Code"], image: nil, questions: unshortlisted, key: "k")
        let fullJSON = try #require(requestJSON(fullReq))
        #expect(json.utf8.count * 2 < fullJSON.utf8.count)
    }

    @Test func legacyRouteQuestionsWithoutRequestKeeps254AppCap() {
        let apps = (0..<300).map { "App \($0)" }
        let questions = JevReflexes.routeQuestions(apps: apps)
        guard case .choice(_, let options)? = questions.first(where: { $0.name == "app" })?.question else {
            Issue.record("missing app question")
            return
        }
        #expect(options.count == 255)
    }

    // MARK: - JevClient low-latency request configuration

    @Test func clientRequestsDisableCookiesAndCacheAndEnableHTTP3() async throws {
        let askReply = #"{"model":"jev-1.14.0","answers":{"q":{"type":"noul","noul":0.5}},"usage":{"input_tokens":10,"output_tokens":2}}"#
        let modelsReply = #"{"models":[{"name":"jev-1.14.0"}]}"#
        let transport = FakeTransport([.init(status: 200, body: askReply), .init(status: 200, body: modelsReply)])
        let client = makeClient(transport)

        _ = try await client.ask(state: ["request": "hi"], questions: [JevNamedQuestion("q", .noul(instructions: "ok?"))])
        #expect(await client.prewarm())

        #expect(transport.requests.count == 2)
        for request in transport.requests {
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            #expect(request.httpShouldHandleCookies == false)
            #expect(request.networkServiceType == .responsiveData)
            #expect(request.assumesHTTP3Capable == true)
        }
    }
}
