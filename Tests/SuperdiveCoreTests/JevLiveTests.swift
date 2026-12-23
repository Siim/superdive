import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import SuperdiveCore

private let isLive = ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"
/// The Jev a new Superdive asks, or `SUPERDIVE_JEV_MODEL` to compare another.
private let jevModel = ProcessInfo.processInfo.environment["SUPERDIVE_JEV_MODEL"] ?? ServiceSettings().jevModel

/// Real Jev calls. Run with `SUPERDIVE_LIVE=1` and `JEV_API_KEY` (or `TYPESAFE_API_KEY`) set.
@Suite(.enabled(if: isLive, "set SUPERDIVE_LIVE=1 to call the real Jev API"), .serialized)
struct JevLiveTests {
    private var apiKey: String? {
        let env = ProcessInfo.processInfo.environment
        return env["JEV_API_KEY"] ?? env["TYPESAFE_API_KEY"]
    }

    private func key() throws -> String {
        guard let apiKey, !apiKey.isEmpty else { try skipLive("no Jev key: set JEV_API_KEY") }
        return apiKey
    }

    private func ms(_ duration: Duration) -> String {
        String(format: "%.0f ms", Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15)
    }

    @Test func modelsAndPinnedModel() async throws {
        let key = try key()
        let transport = URLSessionTransport()
        print("[live] models:", try await JevClient(apiKey: key, model: "jev-latest", transport: transport).models())
        // `jev-latest` can stay behind a release for weeks: 1.16 was out as `jev-preview` alone.
        for model in [jevModel, ServiceSettings().jevVoiceModel, "jev-latest", "jev-preview"] {
            let client = JevClient(apiKey: key, model: model, transport: transport)
            let reply = try await client.ask(state: ["request": "open safari"],
                                             questions: [JevNamedQuestion("single", .noul(instructions: "Does `request` ask for one action?"))])
            print("[live] model \(model) resolved to \(reply.model ?? "?"), \(ms(reply.latency))")
            #expect(reply.answers["single"] != nil, "\(model) didn't answer")
            if model == "jev-preview" {
                #expect(reply.model == "jev-1.16.0", "another Jev is out: run OpenMicLiveTests, JevSightLiveTests and JevRequestsLiveTests with SUPERDIVE_JEV_MODEL set to it, and move what it is better at")
            }
        }
    }

    /// A locked screen shows no menu bar, so there is nothing to find on it.
    private static var isScreenLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    @Test(.enabled(if: !isScreenLocked, "the screen is locked")) func verdictOnRealScreenshot() async throws {
        let key = try key()
        let directory = FileManager.default.temporaryDirectory.appending(path: "superdive-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "screen.jpg")
        try run("/usr/sbin/screencapture", ["-x", "-t", "jpg", file.path])
        try run("/usr/bin/sips", ["-Z", "1024", file.path])
        let data = try Data(contentsOf: file)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let width = try #require(properties[kCGImagePropertyPixelWidth] as? Int)
        let height = try #require(properties[kCGImagePropertyPixelHeight] as? Int)
        print("[live] screenshot \(width)×\(height) px, \(data.count / 1024) KiB")

        let frame = Frame(sequence: 1, capturedAt: .now, image: data, format: .jpeg,
                          pixelSize: CGSize(width: width, height: height), displayFrame: CGRect(x: 0, y: 0, width: width, height: height))
        let client = JevClient(apiKey: key, model: jevModel, transport: URLSessionTransport())
        await client.prewarm()
        let reflexes = JevReflexes(client: client)
        let ask = ReflexAsk(target: "the Apple logo menu at the top-left corner of the screen", screen: true)
        for round in 1...3 {
            let verdict = try await reflexes.verdict(ask, in: Observation(frame: frame, app: AppInfo(name: "Finder")))
            print("[live] verdict #\(round): \(ms(verdict.latency)), box \(verdict.target.map { "t\($0.top) b\($0.bottom) l\($0.left) r\($0.right)" } ?? "nil") conf \(verdict.targetConfidence.map { "\($0)" } ?? "nil"), visible \(verdict.targetVisible ?? -1), screen \(verdict.screen?.rawValue ?? "nil") \(verdict.screenProbabilities.map { "\($0.key.rawValue)=\($0.value)" }.sorted()), usage \(verdict.usage.input)/\(verdict.usage.output)")
            if round == 3 {
                #expect(verdict.target != nil)
                #expect((verdict.target?.centerX ?? 1) < 0.1 && (verdict.target?.centerY ?? 1) < 0.1)
            }
        }
    }

    @Test func routes() async throws {
        let client = JevClient(apiKey: try key(), model: jevModel, transport: URLSessionTransport())
        await client.prewarm()
        let reflexes = JevReflexes(client: client)
        let apps = ["Safari", "Mail", "Messages", "Notes", "Finder", "Google Chrome", "Slack", "Calendar", "Music", "Terminal"]
        let expected: [(String, Intent)] = [("open safari", .openApp), ("scroll down", .scroll), ("press command n", .pressKeys),
                                            ("email Anna that I'm running late", .task)]
        for (request, intent) in expected {
            let route = try await reflexes.route(request, apps: apps)
            print("[live] route \"\(request)\": \(route.intent.rawValue) p=\(route.probability) conf=\(route.confidence) single=\(route.single ?? -1) app=\(route.app ?? "-")(\(route.appProbability ?? -1)) dir=\(route.direction?.rawValue ?? "-") keys=\(route.keys ?? "-")(\(route.keysProbability ?? -1)) \(ms(route.latency)) usage \(route.usage.input)/\(route.usage.output)")
            #expect(route.intent == intent, "\(request)")
        }
    }

    private func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SuperdiveError.invalidOutput("\(executable) exited \(process.terminationStatus)")
        }
    }
}
