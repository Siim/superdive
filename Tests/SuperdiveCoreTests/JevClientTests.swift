import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

private let noulReply = #"{"model":"jev-1.14.0","answers":{"q":{"type":"noul","noul":0.5}},"usage":{"input_tokens":10,"output_tokens":2}}"#
private let oneNoul = [JevNamedQuestion("q", .noul(instructions: "Is it so?"))]

@Suite struct JevClientTests {
    // MARK: Wire shape

    @Test func imageRequestIsMultipartWithJSONFirstThenImage() async throws {
        let transport = FakeTransport(body: noulReply)
        let frame = makeFrame()
        _ = try await makeClient(transport).ask(state: ["screen": .image, "app": "Safari"], image: frame,
                                                questions: [JevNamedQuestion("t", .box(instructions: "the logo in `screen`"))])
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://api.typesafe.ai/v1/systemone")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        #expect(request.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Images") == "true")
        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        #expect(contentType.hasPrefix("multipart/form-data; boundary="))
        let body = try #require(request.httpBody)
        #expect(request.value(forHTTPHeaderField: "Content-Length") == String(body.count))

        let parts = try #require(parseMultipart(request))
        #expect(parts.map(\.name) == ["request", "screen"])
        #expect(parts[0].headers["content-type"] == "application/json")
        #expect(parts[1].headers["content-type"] == "image/jpeg")
        #expect(parts[1].filename == "screen.jpg")
        #expect(parts[1].body == frame.image)

        let json = parts[0].text
        let ref = try #require(try assetRef(json))
        #expect(UUID(uuidString: ref) != nil)
        #expect(json == """
            {"model":"jev-1.14.0","state":{"screen":"\(ref)","app":"Safari"},\
            "questions":{"t":{"type":"box","instructions":"the logo in `screen`"}},\
            "assets":{"\(ref)":{"type":"image","part":"screen"}}}
            """)
    }

    @Test func pngFrameUsesPNGPart() async throws {
        let transport = FakeTransport(body: noulReply)
        _ = try await makeClient(transport).ask(state: ["screen": .image], image: makeFrame(format: .png), questions: oneNoul)
        let request = try #require(transport.requests.first)
        let parts = try #require(parseMultipart(request))
        #expect(parts[1].headers["content-type"] == "image/png")
        #expect(parts[1].filename == "screen.png")
    }

    @Test func eachRequestGetsAFreshAssetRef() async throws {
        let transport = FakeTransport([.init(status: 200, body: noulReply), .init(status: 200, body: noulReply)])
        let client = makeClient(transport)
        for _ in 0..<2 { _ = try await client.ask(state: ["screen": .image], image: makeFrame(), questions: oneNoul) }
        let refs = try transport.requests.map { try assetRef(try #require(requestJSON($0))) }
        #expect(refs.count == 2 && refs[0] != refs[1])
    }

    @Test func textOnlyRequestHasNoDangerZoneHeaderAndNoAssets() async throws {
        let transport = FakeTransport(body: noulReply)
        _ = try await makeClient(transport).ask(state: ["request": "hi"], questions: oneNoul)
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Images") == nil)
        let parts = try #require(parseMultipart(request))
        #expect(parts.map(\.name) == ["request"])
        #expect(parts[0].text == #"{"model":"jev-1.14.0","state":{"request":"hi"},"questions":{"q":{"type":"noul","instructions":"Is it so?"}}}"#)
    }

    @Test func choiceAndScoreKeepOptionOrder() async throws {
        let transport = FakeTransport(body: noulReply)
        let questions = [
            JevNamedQuestion("z", .choice(instructions: "pick", options: [JevOption("zebra", "Z"), JevOption("apple", "A"), JevOption("mango", "M")])),
            JevNamedQuestion("a", .score(instructions: "rate", levels: ["low", "high"])),
        ]
        _ = try await makeClient(transport).ask(state: ["b": "1", "a": "2"], questions: questions)
        let request = try #require(transport.requests.first)
        #expect(requestJSON(request) == """
            {"model":"jev-1.14.0","state":{"b":"1","a":"2"},"questions":{\
            "z":{"type":"choice","instructions":"pick","criteria":{"zebra":"Z","apple":"A","mango":"M"}},\
            "a":{"type":"score","instructions":"rate","criteria":["low","high"]}}}
            """)
    }

    @Test func encodesEscapesAndNumbers() throws {
        let value: JevValue = ["s": "a\"b\\c\nd\u{01}é😀", "n": 1, "f": 0.25, "b": true, "z": nil, "l": [1, "x"]]
        #expect(try value.encoded(imageRef: nil) == #"{"s":"a\"b\\c\nd\u0001é😀","n":1,"f":0.25,"b":true,"z":null,"l":[1,"x"]}"#)
        let decoded = try JSONSerialization.jsonObject(with: Data(try value.encoded(imageRef: nil).utf8)) as? [String: Any]
        #expect(decoded?["s"] as? String == "a\"b\\c\nd\u{01}é😀")
    }

    // MARK: Validation

    @Test(arguments: [CGSize(width: 279, height: 600), CGSize(width: 1569, height: 900), CGSize(width: 1024, height: 200),
                      CGSize(width: 1024, height: 1600)])
    func rejectsOutOfRangeImages(size: CGSize) async throws {
        let transport = FakeTransport(body: noulReply)
        do {
            _ = try await makeClient(transport).ask(state: ["screen": .image], image: makeFrame(width: size.width, height: size.height),
                                                    questions: oneNoul)
            Issue.record("expected invalidOutput")
        } catch SuperdiveError.invalidOutput(let message) {
            #expect(message.contains("280–1568"))
        }
        #expect(transport.requests.isEmpty)
    }

    @Test(arguments: [CGSize(width: 280, height: 280), CGSize(width: 1568, height: 1568), CGSize(width: 1280, height: 800)])
    func acceptsInRangeImages(size: CGSize) async throws {
        let transport = FakeTransport(body: noulReply)
        _ = try await makeClient(transport).ask(state: ["screen": .image], image: makeFrame(width: size.width, height: size.height),
                                                questions: oneNoul)
        #expect(transport.requests.count == 1)
    }

    @Test func imageMustBeReferencedAndSlotMustHaveImage() async {
        let transport = FakeTransport(body: noulReply)
        await #expect(throws: SuperdiveError.invalidOutput("Jev image is not referenced in the state")) {
            try await makeClient(transport).ask(state: ["app": "x"], image: makeFrame(), questions: oneNoul)
        }
        await #expect(throws: SuperdiveError.invalidOutput("Jev state has an image slot but no image")) {
            try await makeClient(transport).ask(state: ["screen": .image], questions: oneNoul)
        }
        #expect(transport.requests.isEmpty)
    }

    @Test(arguments: [nil, "", "  \n"] as [String?])
    func missingKeyThrowsBeforeSending(key: String?) async {
        let transport = FakeTransport(body: noulReply)
        await #expect(throws: SuperdiveError.missingKey("Jev")) {
            try await makeClient(transport, key: key).ask(state: ["a": "b"], questions: oneNoul)
        }
        #expect(await makeClient(transport, key: key).prewarm() == false)
        #expect(transport.requests.isEmpty)
    }

    // MARK: Decoding

    @Test func decodesAllFourAnswerTypes() throws {
        let json = """
        {"model":"jev-1.14.0","answers":{
          "console":{"type":"box","box":{"top":0.19,"bottom":0.25,"left":0.87,"right":0.96},"confidence":0.91},
          "nullbox":{"type":"box","box":{"top":0.0,"bottom":0.1,"left":0.0,"right":0.1},"confidence":null},
          "visible":{"type":"noul","noul":0.95},
          "app":{"type":"choice","choice":"chrome","confidence":1.0,"probabilities":{"chrome":1.0,"finder":0.0}},
          "mood":{"type":"score","score":1.7,"confidence":0.55,"legend":{"0":"calm","1":"busy","2":"chaotic"},
                  "probabilities":{"0":0.1,"1":0.1,"2":0.8}}
        },"usage":{"input_tokens":1424,"output_tokens":93}}
        """
        let reply = try JevResponse.decode(Data(json.utf8))
        #expect(reply.model == "jev-1.14.0")
        #expect(reply.usage == Usage(input: 1424, output: 93))
        #expect(reply["console"] == .box(JevBox(top: 0.19, bottom: 0.25, left: 0.87, right: 0.96), confidence: 0.91))
        #expect(reply["nullbox"]?.confidence == nil)
        #expect(reply["nullbox"]?.box != nil)
        #expect(reply["visible"] == .noul(0.95))
        #expect(reply["app"] == .choice("chrome", confidence: 1.0, probabilities: ["chrome": 1.0, "finder": 0.0]))
        #expect(reply["mood"] == .score(1.7, confidence: 0.55, legend: ["0": "calm", "1": "busy", "2": "chaotic"],
                                        probabilities: ["0": 0.1, "1": 0.1, "2": 0.8]))
    }

    @Test func rejectsUnknownAnswerTypeAndGarbage() {
        #expect(throws: SuperdiveError.invalidOutput("Jev answer x has unknown type banana")) {
            try JevResponse.decode(Data(#"{"answers":{"x":{"type":"banana"}}}"#.utf8))
        }
        #expect(throws: SuperdiveError.invalidOutput("Jev answer x has no noul")) {
            try JevResponse.decode(Data(#"{"answers":{"x":{"type":"noul"}}}"#.utf8))
        }
        #expect(throws: SuperdiveError.invalidOutput("Jev reply is not valid JSON")) {
            try JevResponse.decode(Data("<html>".utf8))
        }
    }

    // MARK: Errors and retry

    @Test func maps401WithoutEchoingTheBodyOrRetrying() async {
        let transport = FakeTransport(status: 401, body: #"{"detail":{"error_type":"authentication_error","message":"Cannot authenticate"}}"#)
        await #expect(throws: SuperdiveError.jev(status: 401, message: "the Jev key was rejected")) {
            try await makeClient(transport).ask(state: ["a": "b"], questions: oneNoul)
        }
        #expect(transport.requests.count == 1)
    }

    @Test func maps422DetailArrayWithoutInput() async throws {
        let body = #"{"detail":[{"type":"missing","loc":["body","questions","a","choice","criteria"],"msg":"Field required","input":"SECRET TYPED TEXT"},{"type":"x","loc":["body"],"msg":"y"}]}"#
        let transport = FakeTransport(status: 422, body: body)
        do {
            _ = try await makeClient(transport).ask(state: ["a": "b"], questions: oneNoul)
            Issue.record("expected an error")
        } catch let error as SuperdiveError {
            #expect(error == .jev(status: 422, message: "questions.a.choice.criteria: Field required (+1 more)"))
            #expect(!error.description.contains("SECRET"))
        }
    }

    @Test(arguments: [
        (400, #"{"detail":{"error_type":"api_usage_error","message":"Unknown model: jev-bogus"}}"#, "Unknown model: jev-bogus"),
        (400, #"{"detail":"Every asset must be referenced"}"#, "Every asset must be referenced"),
        (400, "not json", "bad request"),
        (413, #"{"detail":"too big"}"#, "request too large"),
        (415, "", "unsupported media type"),
        (500, "", "server error"),
    ])
    func mapsOtherErrors(status: Int, body: String, message: String) async {
        let transport = FakeTransport(status: status, body: body)
        await #expect(throws: SuperdiveError.jev(status: status, message: message)) {
            try await makeClient(transport).ask(state: ["a": "b"], questions: oneNoul)
        }
        #expect(transport.requests.count == 1)
    }

    @Test func retries429OnceThenSucceeds() async throws {
        let transport = FakeTransport([.init(status: 429, body: #"{"detail":"slow down"}"#), .init(status: 200, body: noulReply)])
        let recorder = SleepRecorder()
        let reply = try await makeClient(transport, recorder: recorder).ask(state: ["a": "b"], questions: oneNoul)
        #expect(reply["q"] == .noul(0.5))
        #expect(reply.attempts == 2)
        #expect(transport.requests.count == 2)
        #expect(transport.requests[0].httpBody == transport.requests[1].httpBody)
        #expect(recorder.recorded == [.milliseconds(150)])
    }

    @Test func gives529UpAfterTwoAttempts() async {
        let transport = FakeTransport([.init(status: 529, body: ""), .init(status: 529, body: ""), .init(status: 200, body: noulReply)])
        await #expect(throws: SuperdiveError.jev(status: 529, message: "Jev is overloaded, try again shortly")) {
            try await makeClient(transport).ask(state: ["a": "b"], questions: oneNoul)
        }
        #expect(transport.requests.count == 2)
    }

    @Test(arguments: [(nil, 150), ("0", 150), ("0.4", 400), ("5", 1000), ("junk", 150)] as [(String?, Int)])
    func retryDelayIsBounded(retryAfter: String?, milliseconds: Int) async throws {
        let headers = retryAfter.map { ["Retry-After": $0] } ?? [:]
        let transport = FakeTransport([.init(status: 429, body: "", headers: headers), .init(status: 200, body: noulReply)])
        let recorder = SleepRecorder()
        _ = try await makeClient(transport, recorder: recorder).ask(state: ["a": "b"], questions: oneNoul)
        #expect(recorder.recorded == [.milliseconds(milliseconds)])
    }

    @Test func realRetryWaitsAtLeast150msAndUnderOneSecond() async throws {
        let transport = FakeTransport([.init(status: 429, body: "", headers: ["Retry-After": "120"]), .init(status: 200, body: noulReply)])
        let client = JevClient(apiKey: "k", model: "jev-1.14.0", transport: transport)
        let start = ContinuousClock.now
        let reply = try await client.ask(state: ["a": "b"], questions: oneNoul)
        let elapsed = ContinuousClock.now - start
        // The two minutes asked for are capped at 1 s; a starved runner may finish it late, but never that late.
        #expect(elapsed >= .milliseconds(990) && elapsed < Starved.hang)
        #expect(reply.latency >= .milliseconds(990))

        // 150 ms, not the 1 s cap. Waiting the cap takes 1 s every time, so one quick round of a few is proof, and a busy Mac
        // gets another go.
        var quickest = Duration.seconds(60)
        for _ in 0..<20 where quickest >= .seconds(1) {
            let quick = FakeTransport([.init(status: 529, body: ""), .init(status: 200, body: noulReply)])
            let started = ContinuousClock.now
            _ = try await JevClient(apiKey: "k", model: "jev-1.14.0", transport: quick).ask(state: ["a": "b"], questions: oneNoul)
            quickest = min(quickest, started.duration(to: .now))
        }
        #expect(quickest >= .milliseconds(145) && quickest < .seconds(1))
    }

    @Test func networkErrorsMapToSuperdiveErrors() async {
        let transport = FakeTransport([])  // throws URLError(.badServerResponse)
        await #expect(throws: SuperdiveError.jev(status: 0, message: "network error \(URLError.Code.badServerResponse.rawValue)")) {
            try await makeClient(transport).ask(state: ["a": "b"], questions: oneNoul)
        }
    }

    @Test func rejectsBadQuestionSets() async {
        let transport = FakeTransport(body: noulReply)
        let client = makeClient(transport)
        await #expect(throws: SuperdiveError.self) { try await client.ask(state: ["a": "b"], questions: []) }
        await #expect(throws: SuperdiveError.self) { try await client.ask(state: ["a": "b"], questions: oneNoul + oneNoul) }
        await #expect(throws: SuperdiveError.self) {
            try await client.ask(state: ["a": "b"], questions: [JevNamedQuestion("c", .choice(instructions: "x", options: [JevOption("a", "A"), JevOption("a", "B")]))])
        }
        #expect(transport.requests.isEmpty)
    }

    // MARK: Models and prewarm

    @Test func prewarmAndModelsUseGETModels() async throws {
        let body = #"{"models":[{"name":"jev-latest","description":"x"},{"name":"jev-preview","description":"y"}]}"#
        let transport = FakeTransport([.init(status: 200, body: body), .init(status: 200, body: body)])
        let client = makeClient(transport)
        #expect(await client.prewarm())
        #expect(try await client.models() == ["jev-latest", "jev-preview"])
        #expect(transport.requests.map(\.httpMethod) == ["GET", "GET"])
        #expect(transport.requests.first?.url?.absoluteString == "https://api.typesafe.ai/v1/models")
        #expect(transport.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
    }
}
