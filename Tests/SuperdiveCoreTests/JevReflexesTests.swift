import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct JevReflexesTests {
    private func observation(app: String? = "Safari") -> Observation {
        Observation(frame: makeFrame(sequence: 42), app: app.map { AppInfo(name: $0) })
    }

    // MARK: Verdict

    @Test func verdictRequestHasExactQuestionsInOrder() async throws {
        let transport = FakeTransport(body: #"{"answers":{},"usage":{}}"#)
        let ask = ReflexAsk(doneWhen: "a new empty note is open", target: "the New Note button", screen: true,
                            risk: "Click the Send button", count: true)
        _ = try? await JevReflexes(client: makeClient(transport)).verdict(ask, in: observation())
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Images") == "true")
        let json = try #require(requestJSON(request))
        let ref = try #require(try assetRef(json))
        #expect(json == """
            {"model":"jev-1.14.0","state":{"screen":"\(ref)","app":"Safari"},"questions":{\
            "done":{"type":"noul","instructions":"Is this true in `screen`: a new empty note is open"},\
            "target":{"type":"box","instructions":"the New Note button in `screen`"},\
            "target_visible":{"type":"noul","instructions":"Is the New Note button visible in `screen`?"},\
            "target_count":{"type":"choice","instructions":"How many things in `screen` match this description: the New Note button?",\
            "criteria":{"several":"Two or more things match the description","none":"Nothing matches the description",\
            "one":"Exactly one thing matches the description"}},\
            "screen":{"type":"choice","instructions":"Which of these best describes the app in `screen` right now?","criteria":{\
            "loading":"A spinner, progress bar, blank or half-drawn page, or content that is still loading",\
            "dialog":"An alert, sheet, popover, permission prompt or modal window covers the app's content",\
            "error":"An error message, crash report or 'something went wrong' page is shown",\
            "ready":"The app shows its normal content and could take a click or typing now"}},\
            "risk":{"type":"noul","instructions":"Would doing this send a message or email, delete or overwrite data, \
            spend money, or post something publicly: Click the Send button?"}},\
            "assets":{"\(ref)":{"type":"image","part":"screen"}}}
            """)
    }

    @Test func verdictAsksOnlyForSetFields() {
        #expect(JevReflexes.verdictQuestions(ReflexAsk()).map(\.name) == ["screen"])
        #expect(JevReflexes.verdictQuestions(ReflexAsk(doneWhen: "x", screen: false)).map(\.name) == ["done"])
        #expect(JevReflexes.verdictQuestions(ReflexAsk(target: "t", screen: false)).map(\.name) == ["target", "target_visible"])
        // count needs a target
        #expect(JevReflexes.verdictQuestions(ReflexAsk(screen: false, count: true)).isEmpty)
        #expect(JevReflexes.verdictQuestions(ReflexAsk(doneWhen: "  ", target: "", screen: false, risk: " ")).isEmpty)
    }

    @Test func verdictWithNothingToAskSkipsTheNetwork() async throws {
        let transport = FakeTransport([])
        let verdict = try await JevReflexes(client: makeClient(transport)).verdict(ReflexAsk(screen: false), in: observation())
        #expect(verdict == Verdict(frameSequence: 42))
        #expect(transport.requests.isEmpty)
    }

    @Test func unknownAppIsSaidSo() async throws {
        let transport = FakeTransport(body: #"{"answers":{}}"#)
        _ = try? await JevReflexes(client: makeClient(transport)).verdict(ReflexAsk(), in: observation(app: nil))
        let request = try #require(transport.requests.first)
        let json = try #require(requestJSON(request))
        #expect(json.contains(#""app":"unknown""#))
    }

    @Test func mapsVerdictAnswers() async throws {
        let body = """
        {"model":"jev-1.14.0","answers":{
          "done":{"type":"noul","noul":0.12},
          "target":{"type":"box","box":{"top":0.1,"bottom":0.2,"left":0.3,"right":0.4},"confidence":0.88},
          "target_visible":{"type":"noul","noul":0.97},
          "target_count":{"type":"choice","choice":"one","confidence":0.9,"probabilities":{"several":0.05,"none":0.05,"one":0.9}},
          "screen":{"type":"choice","choice":"ready","confidence":0.8,"probabilities":{"loading":0.1,"dialog":0.05,"error":0.05,"ready":0.8}},
          "risk":{"type":"noul","noul":0.02}
        },"usage":{"input_tokens":1500,"output_tokens":120}}
        """
        let transport = FakeTransport(body: body)
        let ask = ReflexAsk(doneWhen: "d", target: "t", screen: true, risk: "r", count: true)
        let verdict = try await JevReflexes(client: makeClient(transport)).verdict(ask, in: observation())
        #expect(verdict.frameSequence == 42)
        #expect(verdict.done == 0.12)
        #expect(verdict.target == JevBox(top: 0.1, bottom: 0.2, left: 0.3, right: 0.4))
        #expect(verdict.targetConfidence == 0.88)
        #expect(verdict.targetVisible == 0.97)
        #expect(verdict.targetCount == .one)
        #expect(verdict.screen == .ready)
        #expect(verdict.screenConfidence == 0.8)
        #expect(verdict.screenProbabilities == [.loading: 0.1, .dialog: 0.05, .error: 0.05, .ready: 0.8])
        #expect(verdict.risk == 0.02)
        #expect(verdict.usage == Usage(input: 1500, output: 120))
    }

    @Test func missingAnswerIsInvalidOutput() async {
        let transport = FakeTransport(body: #"{"answers":{"done":{"type":"noul","noul":0.9}}}"#)
        await #expect(throws: SuperdiveError.invalidOutput("Jev did not answer screen")) {
            try await JevReflexes(client: makeClient(transport)).verdict(ReflexAsk(doneWhen: "d"), in: observation())
        }
    }

    @Test func combinedVerifyAndLookaheadLocateUsesSeparateQuestionsAndMapsBoth() async throws {
        let body = """
        {"model":"jev-1.14.0","answers":{
          "done":{"type":"noul","noul":0.94},
          "next_target":{"type":"box","box":{"top":0.2,"bottom":0.3,"left":0.4,"right":0.5},"confidence":0.91},
          "next_target_visible":{"type":"noul","noul":0.89},
          "next_target_count":{"type":"choice","choice":"one","confidence":0.95,"probabilities":{"several":0.02,"none":0.03,"one":0.95}},
          "next_risk":{"type":"noul","noul":0.04},
          "next_done":{"type":"noul","noul":0.08},
          "screen":{"type":"choice","choice":"ready","confidence":0.9,"probabilities":{"loading":0.05,"dialog":0.03,"error":0.02,"ready":0.9}}
        },"usage":{"input_tokens":1600,"output_tokens":140}}
        """
        let transport = FakeTransport(body: body)
        let ask = ReflexAsk(
            doneWhen: "Mail is in front",
            screen: true,
            nextTarget: "the New Message button",
            nextCount: true,
            nextRisk: "Click the New Message button, the control as it appears in `screen`",
            nextDoneWhen: "a new message window is open"
        )
        let verdict = try await JevReflexes(client: makeClient(transport)).verdict(ask, in: observation(app: "Mail"))
        #expect(transport.requests.count == 1)
        let names = JevReflexes.verdictQuestions(ask).map(\.name)
        #expect(names == ["done", "next_target", "next_target_visible", "next_target_count", "next_risk", "next_done", "screen"])
        #expect(verdict.done == 0.94)
        #expect(verdict.nextDone == 0.08)
        #expect(verdict.nextTarget == TargetVerdict(
            box: JevBox(top: 0.2, bottom: 0.3, left: 0.4, right: 0.5),
            confidence: 0.91, visible: 0.89, count: .one, risk: 0.04
        ))
        // Step N's own target fields remain nil (no bleed between step N and step N+1).
        #expect(verdict.target == nil)
        #expect(verdict.targetVisible == nil)
        #expect(verdict.risk == nil)
    }

    @Test func multiTargetBatchLocateDeduplicatesRepeatedTargetsAndMapsInOrder() async throws {
        let body = """
        {"model":"jev-1.14.0","answers":{
          "target_0":{"type":"box","box":{"top":0.5,"bottom":0.6,"left":0.1,"right":0.2},"confidence":0.92},
          "target_0_visible":{"type":"noul","noul":0.96},
          "target_0_count":{"type":"choice","choice":"one","confidence":0.95,"probabilities":{"several":0.02,"none":0.03,"one":0.95}},
          "target_0_risk":{"type":"noul","noul":0.01},
          "target_1":{"type":"box","box":{"top":0.5,"bottom":0.6,"left":0.3,"right":0.4},"confidence":0.88},
          "target_1_visible":{"type":"noul","noul":0.94},
          "target_1_count":{"type":"choice","choice":"one","confidence":0.92,"probabilities":{"several":0.04,"none":0.04,"one":0.92}},
          "target_1_risk":{"type":"noul","noul":0.02},
          "target_2":{"type":"box","box":{"top":0.7,"bottom":0.8,"left":0.7,"right":0.8},"confidence":0.95},
          "target_2_visible":{"type":"noul","noul":0.98},
          "target_2_count":{"type":"choice","choice":"one","confidence":0.96,"probabilities":{"several":0.02,"none":0.02,"one":0.96}},
          "target_2_risk":{"type":"noul","noul":0.01},
          "screen":{"type":"choice","choice":"ready","confidence":0.95,"probabilities":{"loading":0.02,"dialog":0.02,"error":0.01,"ready":0.95}}
        },"usage":{"input_tokens":1800,"output_tokens":200}}
        """
        let transport = FakeTransport(body: body)
        let ask = ReflexAsk(
            screen: true,
            count: true,
            targets: ["the 1 key", "the 1 key", "the + key", "the 1 key", "the = key"],
            targetRisks: ["Click the 1 key", "Click the 1 key", "Click the + key", "Click the 1 key", "Click the = key"]
        )
        let names = JevReflexes.verdictQuestions(ask).map(\.name)
        // Only 3 unique target slots queried even though 5 clicks were requested.
        #expect(names == [
            "target_0", "target_0_visible", "target_0_count", "target_0_risk",
            "target_1", "target_1_visible", "target_1_count", "target_1_risk",
            "target_2", "target_2_visible", "target_2_count", "target_2_risk",
            "screen",
        ])

        let verdict = try await JevReflexes(client: makeClient(transport)).verdict(ask, in: observation(app: "Calculator"))
        #expect(transport.requests.count == 1)
        #expect(verdict.targets.count == 5)
        #expect(verdict.targets[0].box == JevBox(top: 0.5, bottom: 0.6, left: 0.1, right: 0.2))
        #expect(verdict.targets[1] == verdict.targets[0])
        #expect(verdict.targets[2].box == JevBox(top: 0.5, bottom: 0.6, left: 0.3, right: 0.4))
        #expect(verdict.targets[3] == verdict.targets[0])
        #expect(verdict.targets[4].box == JevBox(top: 0.7, bottom: 0.8, left: 0.7, right: 0.8))
    }

    // MARK: Pick

    @Test func pickRequestAndMapping() async throws {
        let body = #"{"answers":{"candidate":{"type":"choice","choice":"c2","confidence":0.7,"probabilities":{"c0":0.1,"c1":0.15,"c2":0.75}}}}"#
        let transport = FakeTransport(body: body)
        let result = try await JevReflexes(client: makeClient(transport)).pick(["Reply", " ", "Reply All"], for: "the Reply All button")
        #expect(result.index == 2)
        #expect(result.probability == 0.75)
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Images") == nil)
        #expect(requestJSON(request) == """
            {"model":"jev-1.14.0","state":{"target":"the Reply All button","candidates":{"c0":"Reply","c1":"(no label)","c2":"Reply All"}},\
            "questions":{"candidate":{"type":"choice","instructions":"Which candidate is the one described in `target`?",\
            "criteria":{"c0":"Reply","c1":"(no label)","c2":"Reply All"}}}}
            """)
    }

    @Test func pickEdgeCases() async throws {
        let transport = FakeTransport(body: #"{"answers":{"candidate":{"type":"choice","choice":"c9","confidence":1.0,"probabilities":{}}}}"#)
        let reflexes = JevReflexes(client: makeClient(transport))
        let single = try await reflexes.pick(["Only"], for: "x")
        #expect(single.index == 0 && single.probability == 1)
        #expect(transport.requests.isEmpty)
        await #expect(throws: SuperdiveError.self) { try await reflexes.pick([], for: "x") }
        await #expect(throws: SuperdiveError.invalidOutput("Jev picked no known candidate")) { try await reflexes.pick(["a", "b"], for: "x") }
    }

    // MARK: Route

    @Test func routeRequestHasExactQuestions() async throws {
        let transport = FakeTransport(body: #"{"answers":{}}"#)
        _ = try? await JevReflexes(client: makeClient(transport)).route("open safari", apps: ["Safari", "Google Chrome", "safari", " ", "none"])
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Images") == nil)
        let keys = JevReflexes.keyOptions.map { #""\#($0.label)":"\#($0.description)""# }.joined(separator: ",")
        #expect(requestJSON(request) == """
            {"model":"jev-1.14.0","state":{"request":"open safari"},"questions":{\
            "intent":{"type":"choice","instructions":"What does `request` ask the computer to do?","criteria":{\
            "task":"Needs more than one action, needs new text to be written, or is anything not covered by the other options",\
            "answer":"Asks a question or asks for information, without asking to change anything",\
            "open_app":"Asks only to open, launch, start or switch to one app",\
            "click":"Asks only to click, press or tap one thing on screen",\
            "type_text":"Asks only to type exact words that are given in the request",\
            "press_keys":"Asks only to press one key or keyboard shortcut",\
            "scroll":"Asks only to scroll the current view",\
            "point":"Asks where something is on screen or how to find it, without asking to click it"}},\
            "single":{"type":"noul","instructions":"Does `request` ask for exactly one action, with nothing else to do after it?"},\
            "complexity":{"type":"choice","instructions":"How complex is `request` for an assistant operating the computer?","criteria":{\
            "trivial":"One simple action or a direct question with no multi-step planning or writing needed",\
            "standard":"A few routine steps, writing a short message or note, or navigating inside one app",\
            "complex":"Many steps, coordinating across apps, drawing, detailed editing, or careful reasoning"}},\
            "app":{"type":"choice","instructions":"Which app does `request` name?","criteria":{\
            "Safari":"Safari","Google Chrome":"Google Chrome","none":"The request does not name an app"}},\
            "app_reversed":{"type":"choice","instructions":"Which app does `request` name?","criteria":{\
            "none":"The request does not name an app","Google Chrome":"Google Chrome","Safari":"Safari"}},\
            "direction":{"type":"choice","instructions":"Which way does `request` ask to scroll?","criteria":{\
            "up":"Scroll up a little or a page","down":"Scroll down a little or a page",\
            "top":"Scroll all the way to the top or beginning","bottom":"Scroll all the way to the bottom or end",\
            "none":"The request does not ask to scroll"}},\
            "keys":{"type":"choice","instructions":"Which key or keyboard shortcut does `request` ask to press?","criteria":{\(keys)}}}}
            """)
    }

    @Test func routeWithoutAppsSkipsAppQuestions() {
        #expect(JevReflexes.routeQuestions(apps: []).map(\.name) == ["intent", "single", "complexity", "direction", "keys"])
        #expect(JevReflexes.routeQuestions(apps: ["Mail"]).map(\.name)
                == ["intent", "single", "complexity", "app", "app_reversed", "direction", "keys"])
    }

    @Test func appOptionsCapAt254PlusNone() {
        let apps = (0..<400).map { "App \($0)" }
        let questions = JevReflexes.routeQuestions(apps: apps)
        guard case .choice(_, let options)? = questions.first(where: { $0.name == "app" })?.question else {
            Issue.record("no app question"); return
        }
        #expect(options.count == 255)
        #expect(options.first?.label == "App 0")
        #expect(options.last?.label == "none")
    }

    @Test func everyKeyOptionParses() {
        let labels = JevReflexes.keyOptions.map(\.label).filter { $0 != "none" }
        #expect(labels.count == 30)
        for label in labels { #expect(KeyChord(parsing: label) != nil, "\(label)") }
        #expect(Set(JevReflexes.keyOptions.map(\.label)).count == JevReflexes.keyOptions.count)
    }

    @Test func intentsCoverTheEnum() {
        #expect(Set(JevReflexes.intentOptions.map(\.label)) == Set(Intent.allCases.map(\.rawValue)))
        #expect(JevReflexes.intentOptions.first?.label == "task")
    }

    @Test func complexityOptionsCoverTheEnumAndMapToBrainEffort() {
        #expect(Set(JevReflexes.complexityOptions.map(\.label)) == Set(TaskComplexity.allCases.map(\.rawValue)))
        #expect(JevReflexes.complexityOptions.first?.label == "trivial")
        #expect(TaskComplexity.trivial.brainEffort == .low)
        #expect(TaskComplexity.standard.brainEffort == .medium)
        #expect(TaskComplexity.complex.brainEffort == .high)
    }

    private func routeReply(intent: String = "open_app", complexity: String = "trivial", app: String = "Safari",
                            reversed: String = "Safari", direction: String = "none", keys: String = "none") -> String {
        """
        {"model":"jev-1.14.0","answers":{
          "intent":{"type":"choice","choice":"\(intent)","confidence":0.93,"probabilities":{"task":0.03,"\(intent)":0.95}},
          "single":{"type":"noul","noul":0.91},
          "complexity":{"type":"choice","choice":"\(complexity)","confidence":0.88,"probabilities":{"\(complexity)":0.89}},
          "app":{"type":"choice","choice":"\(app)","confidence":0.99,"probabilities":{"\(app)":0.97,"none":0.03}},
          "app_reversed":{"type":"choice","choice":"\(reversed)","confidence":0.9,"probabilities":{"\(reversed)":0.92,"none":0.08}},
          "direction":{"type":"choice","choice":"\(direction)","confidence":1.0,"probabilities":{"\(direction)":0.99}},
          "keys":{"type":"choice","choice":"\(keys)","confidence":1.0,"probabilities":{"\(keys)":0.98}}
        },"usage":{"input_tokens":900,"output_tokens":80}}
        """
    }

    @Test func mapsRouteWhenBothAppOrdersAgree() async throws {
        let transport = FakeTransport(body: routeReply())
        let route = try await JevReflexes(client: makeClient(transport)).route("open safari", apps: ["Safari", "Mail"])
        #expect(route.intent == .openApp)
        #expect(route.probability == 0.95)
        #expect(route.confidence == 0.93)
        #expect(route.single == 0.91)
        #expect(route.complexity == .trivial)
        #expect(route.complexityProbability == 0.89)
        #expect(route.suggestedEffort == .low)
        #expect(route.app == "Safari")
        #expect(route.appProbability == 0.92)
        #expect(route.context == RouteContext(intent: .openApp, targetApp: "Safari", complexity: .trivial))
        #expect(route.direction == nil)
        #expect(route.keys == nil && route.keysProbability == nil)
        #expect(route.usage == Usage(input: 900, output: 80))
    }

    @Test(arguments: [("trivial", TaskComplexity.trivial, BrainEffort.low),
                      ("standard", TaskComplexity.standard, BrainEffort.medium),
                      ("complex", TaskComplexity.complex, BrainEffort.high)] as [(String, TaskComplexity, BrainEffort)])
    func mapsComplexityToEffortAndContext(raw: String, expected: TaskComplexity, effort: BrainEffort) async throws {
        let transport = FakeTransport(body: routeReply(intent: "task", complexity: raw, app: "Mail", reversed: "Mail"))
        let route = try await JevReflexes(client: makeClient(transport)).route("email Anna", apps: ["Safari", "Mail"])
        #expect(route.complexity == expected)
        #expect(route.complexityProbability == 0.89)
        #expect(route.suggestedEffort == effort)
        #expect(route.context == RouteContext(intent: .task, targetApp: "Mail", complexity: expected))
    }

    @Test func unknownComplexityLeavesEffortNil() async throws {
        let transport = FakeTransport(body: routeReply(intent: "task", complexity: "galaxy_brain", app: "none", reversed: "none"))
        let route = try await JevReflexes(client: makeClient(transport)).route("do stuff", apps: ["Safari", "Mail"])
        #expect(route.complexity == nil)
        #expect(route.complexityProbability == nil)
        #expect(route.suggestedEffort == nil)
        #expect(route.context == RouteContext(intent: .task, targetApp: nil, complexity: nil))
    }

    @Test(arguments: [("Safari", "Mail"), ("none", "none"), ("Safari", "none")])
    func dropsAppWhenOrdersDisagreeOrNone(forward: String, backward: String) async throws {
        let transport = FakeTransport(body: routeReply(app: forward, reversed: backward))
        let route = try await JevReflexes(client: makeClient(transport)).route("open it", apps: ["Safari", "Mail"])
        #expect(route.app == nil && route.appProbability == nil)
    }

    @Test func mapsScrollAndKeys() async throws {
        let transport = FakeTransport([.init(status: 200, body: routeReply(intent: "scroll", direction: "down")),
                                       .init(status: 200, body: routeReply(intent: "press_keys", keys: "cmd+n"))])
        let reflexes = JevReflexes(client: makeClient(transport))
        let scroll = try await reflexes.route("scroll down", apps: ["Safari"])
        #expect(scroll.intent == .scroll && scroll.direction == .down)
        let keys = try await reflexes.route("press command n", apps: ["Safari"])
        #expect(keys.intent == .pressKeys && keys.keys == "cmd+n" && keys.keysProbability == 0.98)
    }

    @Test func unknownIntentIsInvalidOutput() async {
        let transport = FakeTransport(body: routeReply(intent: "dance"))
        await #expect(throws: SuperdiveError.invalidOutput("Jev returned no known intent")) {
            try await JevReflexes(client: makeClient(transport)).route("dance", apps: ["Safari"])
        }
    }

    // MARK: Follow-up

    private func sampleRecent(facts: [RecordedTaskFact]? = nil, sensitive: Bool = false) -> RecentTaskRecord {
        let defaultFacts = [
            RecordedTaskFact(id: "f0", did: "typed", what: "To", value: "anna@example.com"),
            RecordedTaskFact(id: "f1", did: "typed", what: "Subject", value: "Late today"),
        ]
        return RecentTaskRecord(
            request: "write Anna an email saying I'm late",
            outcome: "done",
            stopped: false,
            sensitive: sensitive,
            reply: "Drafted the email.",
            app: "Mail",
            window: "Late today",
            steps: ["Type \"anna@example.com\" into To", "Type \"Late today\" into Subject"],
            facts: facts ?? defaultFacts,
            sentSteps: [],
            secondsAgo: 25
        )
    }

    @Test func followUpRequestHasExactStateAndQuestions() async throws {
        let transport = FakeTransport(body: #"{"answers":{}}"#)
        _ = try? await JevReflexes(client: makeClient(transport)).followUp("what's the subject?", recent: sampleRecent())
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Images") == nil)
        #expect(requestJSON(request) == """
            {"model":"jev-1.14.0","state":{"question":"what's the subject?","recent":{\
            "request":"write Anna an email saying I'm late","outcome":"done","seconds_ago":25,"app":"Mail",\
            "window":"Late today","reply":"Drafted the email.","sent":"not sent: no send step ran",\
            "facts":[{"id":"f0","did":"typed","what":"To","value":"anna@example.com"},\
            {"id":"f1","did":"typed","what":"Subject","value":"Late today"}]}},"questions":{\
            "route":{"type":"choice","instructions":"`question` follows the last task in `recent`. Should the Brain handle it, \
            or is `question` strictly a read-only question answered from `recent`?","criteria":{\
            "brain":"Asks to do, edit, change, send, re-send, click, type, undo or write anything, starts a new task, \
            is ambiguous, or cannot be answered from `recent` alone",\
            "sent_status":"Strictly asks whether the last task sent, posted, published or submitted something, \
            without asking to send or change anything",\
            "recall_detail":"Strictly asks to recall a recorded detail or outcome from `recent` \
            (subject, recipient, typed text, control picked, app, reply, or whether it finished), \
            without asking to do or change anything"}},\
            "acts":{"type":"noul","instructions":"Does `question` ask the computer to do, edit, change, click, type, send or open anything?"},\
            "fact":{"type":"choice","instructions":"Which fact in `recent` answers `question`?","criteria":{\
            "none":"No fact in `recent` answers `question`","f0":"typed To: anna@example.com","f1":"typed Subject: Late today"}},\
            "fact_reversed":{"type":"choice","instructions":"Which fact in `recent` answers `question`?","criteria":{\
            "f1":"typed Subject: Late today","f0":"typed To: anna@example.com","none":"No fact in `recent` answers `question`"}}}}
            """)
    }

    @Test func followUpWithoutFactsOmitsFactQuestions() async throws {
        let transport = FakeTransport(body: #"{"answers":{}}"#)
        let stopped = RecentTaskRecord(
            request: "send the email",
            outcome: "stopped by the user",
            stopped: true,
            app: "Mail",
            sentSteps: [RecordedSendStep(stepSummary: "Click the Send button", pastPhrase: "clicked Send in Mail",
                                         nounPhrase: "the Send click in Mail", gerundPhrase: "clicking Send in Mail",
                                         app: "Mail", status: .blockedBeforeFiring)],
            secondsAgo: 10
        )
        _ = try? await JevReflexes(client: makeClient(transport)).followUp("is it sent?", recent: stopped)
        let request = try #require(transport.requests.first)
        let json = try #require(requestJSON(request))
        #expect(JevReflexes.followUpQuestions(facts: []).map(\.name) == ["route", "acts"])
        #expect(!json.contains(#""fact":"#))
        #expect(!json.contains(#""fact_reversed":"#))
        #expect(json.contains(#""sent":"not sent: stopped before clicking Send in Mail""#))
    }

    @Test func followUpRouteOptionsCoverEnumWithBrainFirst() {
        #expect(Set(JevReflexes.followUpRouteOptions.map(\.label)) == Set(FollowUpRoute.allCases.map(\.rawValue)))
        #expect(JevReflexes.followUpRouteOptions.first?.label == "brain")
    }

    private func followUpReply(route: String = "recall_detail", routeProb: Double = 0.96, acts: Double = 0.02,
                               fact: String? = "f1", factProb: Double = 0.95,
                               factReversed: String? = "f1", factReversedProb: Double = 0.91) -> String {
        var answers: [String] = [
            #""route":{"type":"choice","choice":"\#(route)","confidence":0.94,"probabilities":{"brain":0.02,"\#(route)":\#(routeProb)}}"#,
            #""acts":{"type":"noul","noul":\#(acts)}"#,
        ]
        if let fact, let factReversed {
            answers.append(#""fact":{"type":"choice","choice":"\#(fact)","confidence":0.95,"probabilities":{"\#(fact)":\#(factProb),"none":0.02}}"#)
            answers.append(#""fact_reversed":{"type":"choice","choice":"\#(factReversed)","confidence":0.92,"probabilities":{"\#(factReversed)":\#(factReversedProb),"none":0.03}}"#)
        }
        return #"{"model":"jev-1.14.0","answers":{"# + answers.joined(separator: ",") + #"},"usage":{"input_tokens":420,"output_tokens":38}}"#
    }

    @Test func followUpMapsAgreedFactAndUsage() async throws {
        let transport = FakeTransport(body: followUpReply())
        let result = try #require(try await JevReflexes(client: makeClient(transport)).followUp("what's the subject?", recent: sampleRecent()))
        #expect(result.route == .recallDetail)
        #expect(result.probability == 0.96)
        #expect(result.confidence == 0.94)
        #expect(result.acts == 0.02)
        #expect(result.factID == "f1")
        #expect(result.factProbability == 0.91)
        #expect(result.usage == Usage(input: 420, output: 38))
    }

    @Test(arguments: [("f1", "f0"), ("none", "none"), ("f1", "none")])
    func followUpDropsFactWhenOrdersDisagreeOrPickNone(forward: String, backward: String) async throws {
        let transport = FakeTransport(body: followUpReply(fact: forward, factReversed: backward))
        let result = try #require(try await JevReflexes(client: makeClient(transport)).followUp("what's the subject?", recent: sampleRecent()))
        #expect(result.factID == nil)
        #expect(result.factProbability == nil)
    }

    @Test func followUpUnknownRouteOrMissingAnswerThrowsInvalidOutput() async {
        let unknown = FakeTransport(body: followUpReply(route: "execute"))
        await #expect(throws: SuperdiveError.invalidOutput("Jev returned no known follow-up route")) {
            _ = try await JevReflexes(client: makeClient(unknown)).followUp("is it sent?", recent: sampleRecent())
        }
        let missingActs = FakeTransport(body: #"{"answers":{"route":{"type":"choice","choice":"sent_status","confidence":0.95,"probabilities":{"sent_status":0.95}}}}"#)
        await #expect(throws: SuperdiveError.invalidOutput("Jev did not answer acts")) {
            _ = try await JevReflexes(client: makeClient(missingActs)).followUp("is it sent?", recent: sampleRecent(facts: []))
        }
    }

    @Test func followUpSkipsNetworkForSensitiveTask() async throws {
        let transport = FakeTransport([])
        let result = try await JevReflexes(client: makeClient(transport)).followUp("is it sent?", recent: sampleRecent(sensitive: true))
        #expect(result == nil)
        #expect(transport.requests.isEmpty)
    }
}
