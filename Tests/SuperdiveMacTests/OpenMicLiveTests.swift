@preconcurrency import AVFAudio
import Foundation
import Testing
import SuperdiveCore
@testable import SuperdiveMac

/// The open mic against the real services: Jev's addressee check on a fixture set, and Scribe end to end through the
/// speech gate with `say` recordings played by `FileAudioSource` (never through the speakers). Off unless
/// `SUPERDIVE_LIVE=1`; keys come from the environment or the dev.env file and are never printed.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"), .serialized)
struct OpenMicLiveTests {
    private var keys: KeyStore { KeyStore(secrets: NoKeychain()) }

    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    // MARK: Addressed speech

    struct Fixture: Sendable {
        var utterance: String
        var app: String
        var bundleID: String
        var task: String?
        var since: Int?
        var addressed: Bool
    }

    static let fixtures: [Fixture] = [
        Fixture(utterance: "Open Safari and search for weather in Tallinn", app: "Finder", bundleID: "com.apple.finder", addressed: true),
        Fixture(utterance: "Scroll down", app: "Safari", bundleID: "com.apple.Safari", addressed: true),
        Fixture(utterance: "Actually make it about snow", app: "Notes", bundleID: "com.apple.Notes",
                task: "write a poem about rain in a new note", since: 4, addressed: true),
        Fixture(utterance: "Email Anna that I'm running late", app: "Mail", bundleID: "com.apple.mail", addressed: true),
        Fixture(utterance: "Undo that", app: "Notes", bundleID: "com.apple.Notes", task: "type the shopping list", since: 6,
                addressed: true),
        Fixture(utterance: "What's on my calendar tomorrow?", app: "Calendar", bundleID: "com.apple.iCal", addressed: true),
        Fixture(utterance: "And make a new note called groceries", app: "Notes", bundleID: "com.apple.Notes",
                task: "open Notes", since: 2, addressed: true),
        Fixture(utterance: "Make the title bigger", app: "Pages", bundleID: "com.apple.iWork.Pages",
                task: "make a title page for my report", since: 3, addressed: true),
        Fixture(utterance: "Switch to Terminal", app: "Safari", bundleID: "com.apple.Safari", addressed: true),
        Fixture(utterance: "Open Notes and make a new note called groceries", app: "Finder", bundleID: "com.apple.finder",
                addressed: true),
        Fixture(utterance: "What time is dinner?", app: "Safari", bundleID: "com.apple.Safari", since: 40, addressed: false),
        Fixture(utterance: "Yeah, I'll call you back in five minutes", app: "Safari", bundleID: "com.apple.Safari",
                addressed: false),
        Fixture(utterance: "Honey, can you grab the mail on your way in?", app: "Notes", bundleID: "com.apple.Notes",
                addressed: false),
        Fixture(utterance: "Welcome back to the channel, today we're unboxing the new MacBook", app: "Safari",
                bundleID: "com.apple.Safari", addressed: false),
        Fixture(utterance: "The Federal Reserve announced today that interest rates will remain unchanged", app: "Safari",
                bundleID: "com.apple.Safari", addressed: false),
        Fixture(utterance: "Can everyone see my screen?", app: "zoom.us", bundleID: "us.zoom.xos", addressed: false),
        Fixture(utterance: "I think we should push the launch to next week", app: "Microsoft Teams",
                bundleID: "com.microsoft.teams2", addressed: false),
        Fixture(utterance: "Thanks for watching, and don't forget to subscribe", app: "Safari", bundleID: "com.apple.Safari",
                addressed: false),
        Fixture(utterance: "Did you feed the cat this morning?", app: "Mail", bundleID: "com.apple.mail", since: 90,
                addressed: false),
        Fixture(utterance: "Okay so the next slide is about revenue", app: "Keynote", bundleID: "com.apple.iWork.Keynote",
                addressed: false),
        // While a task runs the bar is `AddressPolicy.taskUnderWayThreshold`, so side talk said then must still score
        // under it and short follow-ups must clear it; just after a command (no task) the standard bar stays.
        Fixture(utterance: "Honey, can you grab the mail on your way in?", app: "Safari", bundleID: "com.apple.Safari",
                task: "find flights to Rome next week", since: 5, addressed: false),
        Fixture(utterance: "Yeah, I'll call you back in five minutes", app: "Mail", bundleID: "com.apple.mail",
                task: "reply to Anna's email", since: 8, addressed: false),
        Fixture(utterance: "Did you feed the cat this morning?", app: "Notes", bundleID: "com.apple.Notes", since: 12,
                addressed: false),
        Fixture(utterance: "Thanks for watching, and don't forget to subscribe", app: "Safari",
                bundleID: "com.apple.Safari", task: "play the next video", since: 10, addressed: false),
        Fixture(utterance: "No, the second one", app: "Safari", bundleID: "com.apple.Safari",
                task: "find flights to Rome next week", since: 7, addressed: true),
        Fixture(utterance: "Keep going", app: "Mail", bundleID: "com.apple.mail", task: "reply to Anna's email",
                since: 15, addressed: true),
        Fixture(utterance: "Now open the first result", app: "Safari", bundleID: "com.apple.Safari", since: 9,
                addressed: true),
        Fixture(utterance: "Why did it stop?", app: "Safari", bundleID: "com.apple.Safari",
                task: "find flights to Rome next week", since: 20, addressed: true),
    ]

    @Test func addressedSpeechOnTheFixtureSet() async throws {
        let key = try keys.require(.jev)
        let client = JevClient(apiKey: key, model: "jev-1.14.0", transport: URLSessionTransport())
        await client.prewarm()
        let reflexes = JevReflexes(client: client)
        var right = 0
        var latencies: [Double] = []
        for fixture in Self.fixtures {
            let context = AddressContext(utterance: fixture.utterance, frontmostApp: fixture.app,
                                         frontmostBundleID: fixture.bundleID, activeTask: fixture.task,
                                         secondsSinceLastCommand: fixture.since)
            let answer = try await reflexes.addressed(context)
            let taken = AddressPolicy.isAddressed(answer.probability, context: context)
            if taken == fixture.addressed { right += 1 }
            latencies.append(Self.ms(answer.latency))
            print(String(format: "── addressed %@ p=%.2f (bar %.2f) %4.0f ms  %@ \"%@\"", taken == fixture.addressed ? "ok " : "BAD",
                         answer.probability, AddressPolicy.threshold(for: context), Self.ms(answer.latency),
                         fixture.addressed ? "to Superdive" : "side talk  ", fixture.utterance))
        }
        latencies.sort()
        print(String(format: "── addressed: %d/%d right, p50 %.0f ms, p95 %.0f ms", right, Self.fixtures.count,
                     latencies[latencies.count / 2], latencies[Int(Double(latencies.count) * 0.95) - 1]))
        #expect(Double(right) / Double(Self.fixtures.count) >= 0.9, "G7: at least 90% right")
    }

    // MARK: Scribe through the gate

    struct Run {
        var title: String
        var speechStart: Duration = .zero
        var speechEnd: Duration = .zero
        var events: [(at: Duration, event: TranscriptEvent)] = []
        var stats = OpenMicStats()
        var audioSeconds = 0.0

        var commits: [(at: Duration, text: String)] {
            events.compactMap { if case .committed(let text) = $0.event, !text.isEmpty { ($0.at, text) } else { nil } }
        }

        var firstPartial: Duration? {
            events.first { if case .partial(let text) = $0.event { !text.isEmpty } else { false } }?.at
        }

        func report() {
            print("── \(title)")
            for (at, event) in events {
                switch event {
                case .partial(let text) where !text.isEmpty: print(String(format: "   %6.0f ms  partial    \"%@\"", ms(at), text))
                case .committed(let text): print(String(format: "   %6.0f ms  COMMITTED  \"%@\"", ms(at), text))
                case .started: print(String(format: "   %6.0f ms  session_started", ms(at)))
                case .turn(let probability): print(String(format: "   %6.0f ms  turn %.2f", ms(at), probability))
                case .error(let kind, _): print(String(format: "   %6.0f ms  error %@", ms(at), kind.rawValue))
                default: break
                }
            }
            let last = commits.last.map { ms($0.at - speechEnd) } ?? .nan
            print(String(format: "   speech %.0f-%.0f ms | first partial %+.0f ms after speech start | last commit %+.0f ms after speech end | commits %d (client %d) | connects %d, gate open to session_started %.0f ms | idle closes %d | audio sent %.1f s of %.1f s",
                         ms(speechStart), ms(speechEnd), firstPartial.map { ms($0 - speechStart) } ?? .nan, last,
                         commits.count, stats.clientCommits, stats.connects, stats.lastConnect.map(ms) ?? .nan, stats.idleCloses,
                         Double(stats.chunksSent) * 0.04, audioSeconds))
        }
    }

    /// Says `phrase` into a file, plays it through the gate into Ears at real-time pace, and records what comes back.
    func run(_ title: String, phrase: String, clientCommit: Bool = true, idleSocket: Duration = .seconds(12)) async throws -> Run {
        let key = try keys.require(.elevenLabs)
        let url = try await sayFile(phrase, name: "openmic")
        defer { try? FileManager.default.removeItem(at: url) }
        let audio = try FileAudioSource.read(url)
        let samples = Array(UnsafeBufferPointer(start: audio.floatChannelData![0], count: Int(audio.frameLength)))
        let rate = audio.format.sampleRate
        let leadIn = 0.5
        var result = Run(title: title)
        result.speechStart = .seconds(leadIn + Double(samples.firstIndex { abs($0) > 0.01 } ?? 0) / rate)
        result.speechEnd = .seconds(leadIn + Double(samples.lastIndex { abs($0) > 0.01 } ?? 0) / rate)
        result.audioSeconds = leadIn + Double(audio.frameLength) / rate + 3

        let source = FileAudioSource(url: url, leadIn: .milliseconds(500), trailing: .seconds(3))
        let ears = Ears(microphone: source, computer: FileAudioSource(url: url, gate: nil),
                        listenConfig: .openMic(languageCode: "en")) { config in
            ScribeSession(config: config, apiKey: key)
        }
        await ears.setClientTurnCommit(clientCommit)
        await ears.setIdleSocketTimeout(idleSocket)
        let start = ContinuousClock.now
        let events = try await ears.listen(keyterms: ["Safari", "Notes", "Tallinn", "Terminal"])
        for await event in events { result.events.append((.now - start, event)) }
        result.stats = await ears.stats
        return result
    }

    static let short = "Open Safari."
    static let medium = "Open Safari and search for weather in Tallinn."
    static let pause = "Open Notes. [[slnc 1500]] And make a new note called groceries."

    @Test func commitLatencyWithAndWithoutTheClientCommit() async throws {
        var lines: [String] = []
        for (name, phrase) in [("short", Self.short), ("medium", Self.medium)] {
            for clientCommit in [true, false] {
                let result = try await run("\(name), client commit \(clientCommit ? "on" : "off")", phrase: phrase,
                                           clientCommit: clientCommit)
                result.report()
                let commit = try #require(result.commits.last, "\(name): no commit")
                #expect(result.commits.count == 1)
                #expect(commit.text.lowercased().contains("safari"))
                lines.append(String(format: "%@ client %@: commit %+.0f ms after speech end", name, clientCommit ? "on " : "off",
                                    Self.ms(commit.at - result.speechEnd)))
                #expect(result.stats.chunksSent > 0)
                // Only speech is billed: the pre-roll, the words and the 2 s hang, not the lead-in or the tail.
                #expect(Double(result.stats.chunksSent) * 0.04 < result.audioSeconds - 0.5)
            }
        }
        print("── summary\n   " + lines.joined(separator: "\n   "))
    }

    @Test func aSpokenStopIsCommittedOnLocalSilence() async throws {
        var lines: [String] = []
        for phrase in ["Stop.", "No, stop!", "Wait."] {
            let result = try await run("panic: \(phrase)", phrase: phrase)
            result.report()
            let commit = try #require(result.commits.last, "\(phrase): no commit")
            #expect(SpokenControl.parse(commit.text) != nil, "\(commit.text)")
            let after = Self.ms(commit.at - result.speechEnd)
            lines.append(String(format: "%@ commit %+.0f ms after speech end (client commits %d)", phrase, after,
                                result.stats.clientCommits))
            #expect(after < 1500, "well before Scribe's own 1.5 s of silence plus its round trip")
        }
        print("── summary\n   " + lines.joined(separator: "\n   "))
    }

    @Test func aThinkingPauseIsOneRequestOrAFollowUp() async throws {
        let result = try await run("1.5 s thinking pause", phrase: Self.pause)
        result.report()
        let text = result.commits.map(\.text).joined(separator: " | ").lowercased()
        #expect(text.contains("notes") && text.contains("groceries"), "both parts are heard: \(text)")
        #expect(result.commits.count <= 2)
    }

    @Test func theSocketClosesWhenIdleAndReopensOnSpeech() async throws {
        let result = try await run("idle close after 4 s, then speech again", phrase: "Open Safari. [[slnc 6500]] Scroll down.",
                                   idleSocket: .seconds(4))
        result.report()
        #expect(result.stats.connects == 2)
        #expect(result.stats.idleCloses == 1)
        #expect(result.commits.count == 2)
        #expect(result.commits.last?.text.lowercased().contains("scroll") == true, "the words that reopened it aren't lost")
    }
}

private struct NoKeychain: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}
