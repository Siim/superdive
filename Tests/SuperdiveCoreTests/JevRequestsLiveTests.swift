import Foundation
import Testing
@testable import SuperdiveCore

/// What Jev makes of requests whose meaning is known, in English and Estonian. `SUPERDIVE_JEV_MODEL` compares another Jev with
/// the one a new Superdive asks.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1", "set SUPERDIVE_LIVE=1 to call the real Jev API"), .serialized)
struct JevRequestsLiveTests {
    @Test func whatJevMakesOfRequests() async throws {
        let env = ProcessInfo.processInfo.environment, model = env["SUPERDIVE_JEV_MODEL"] ?? ServiceSettings().jevModel, limits = PilotSettings()
        guard let key = env["JEV_API_KEY"] ?? env["TYPESAFE_API_KEY"], !key.isEmpty else { try skipLive("no Jev key: set JEV_API_KEY") }
        let reflexes = JevReflexes(client: JevClient(apiKey: key, model: model, transport: URLSessionTransport()))
        let apps = ["Safari", "Mail", "Messages", "Notes", "Finder", "Google Chrome", "Slack", "Calendar", "Music", "Terminal", "Calculator"]
        let requests: [(String, Set<Intent>)] = [
            ("open safari", [.openApp]), ("ava märkmed", [.openApp]), ("switch to Slack", [.openApp]), ("ava kalkulaator", [.openApp]),
            ("scroll down", [.scroll]), ("keri alla", [.scroll]), ("go to the bottom of the page", [.scroll, .pressKeys]),
            ("press command n", [.pressKeys]), ("vajuta enter", [.pressKeys]), ("undo", [.pressKeys, .task]),
            ("click the Save button", [.click]), ("vajuta nuppu Salvesta", [.click]), ("click the second link", [.click]),
            ("type hello world", [.typeText]), ("kirjuta tere hommikust", [.typeText]),
            ("where is the export button", [.point]), ("näita kus on seaded", [.point, .task]),
            ("email Anna that I'm running late", [.task]), ("saada Annale kiri et ma hilinen", [.task]),
            ("open notes and write a shopping list", [.task]), ("find the cheapest flight to Riga and put it in my calendar", [.task]),
            ("delete all the emails from Mark", [.task]), ("what does this error mean", [.answer, .task]), ("mis kell on", [.answer, .task]),
        ]
        var wrong: [String] = [], wronglyDirect: [String] = []
        for (request, intents) in requests {
            let route = try await reflexes.route(request, apps: apps)
            if !intents.contains(route.intent) { wrong.append("\(request): \(route.intent.rawValue) \(route.probability)") }
            // What the Router does itself, without the Brain.
            let isDirect = route.intent != .task && route.intent != .answer && route.probability >= limits.routeThreshold && (route.single ?? 0) >= limits.singleThreshold
            if isDirect, !intents.contains(route.intent) { wronglyDirect.append("\(request): \(route.intent.rawValue)") }
        }
        print("── \(model) requests: right \(requests.count - wrong.count)/\(requests.count), wrong and done at once \(wronglyDirect.count)")
        for line in wrong + wronglyDirect.map({ "at once: \($0)" }) { print("   ✗ \(line)") }
        #expect(wronglyDirect.isEmpty)
        #expect(wrong.count * 10 <= requests.count)
    }
}
