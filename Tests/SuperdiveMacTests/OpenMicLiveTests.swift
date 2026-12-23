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
    /// The two a new Superdive asks, or `SUPERDIVE_JEV_MODEL` for both, to compare another.
    private func reflexes(key: String) async -> JevReflexes {
        let service = ServiceSettings(), other = ProcessInfo.processInfo.environment["SUPERDIVE_JEV_MODEL"]
        func client(_ model: String) -> JevClient { JevClient(apiKey: key, model: other ?? model, transport: URLSessionTransport()) }
        let reflexes = JevReflexes(client: client(service.jevModel), listener: client(service.jevVoiceModel))
        await reflexes.client.prewarm()
        return reflexes
    }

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
        let reflexes = await reflexes(key: key)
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

    typealias Said = (words: String, app: String, last: String?, since: Int?)

    /// Said to Superdive with no task running: plain commands, and the follow-ups, fragments and rambling the filter used
    /// to drop (23 of these 96 at the bar of 0.65, before Jev knew the last request).
    static let commands: [Said] = [
        ("Open Safari and search for weather in Tallinn", "Finder", nil, nil),
        ("Scroll down", "Safari", nil, nil),
        ("Open T3 Code", "Finder", nil, nil),
        ("Close this window", "Google Chrome", nil, nil),
        ("Go to GitHub", "Google Chrome", nil, nil),
        ("What's on my screen?", "Google Chrome", nil, nil),
        ("Click the first one", "Google Chrome", "search for flights to Rome", 12),
        ("No, not that one", "Google Chrome", "click the settings button", 8),
        ("The other tab", "Google Chrome", "switch to the GitHub tab", 9),
        ("A bit more", "Safari", "scroll down", 6),
        ("Again", "Safari", "scroll down", 5),
        ("Now the blue one", "Freeform", "draw a red circle", 14),
        ("Make it bigger", "Freeform", "draw a red circle", 20),
        ("And a tree next to it", "Freeform", "draw a house", 25),
        ("Draw a sun in the corner", "Freeform", "draw a house", 40),
        ("That didn't work", "Google Chrome", "open the settings page", 10),
        ("You clicked the wrong button", "Google Chrome", "click send", 7),
        ("Try that again", "Google Chrome", "open the settings page", 15),
        ("Send it", "T3 Code", "write a reply that says thanks", 10),
        ("Yes, send it", "T3 Code", "write a reply that says thanks", 10),
        ("Delete the last line", "Notes", "write a shopping list", 18),
        ("Go back", "Safari", "open the first result", 9),
        ("Settings page", "Google Chrome", "open the Superscribe dashboard", 11),
        ("In the new tab", "Google Chrome", "open YouTube", 6),
        ("Can you read that to me?", "Safari", "open the first result", 30),
        ("Why is it so slow?", "Google Chrome", "open the dashboard", 20),
        ("What does this error mean?", "T3 Code", nil, nil),
        ("Check the last thread in T3 Code", "T3 Code", nil, nil),
        ("Tell it to run the tests", "T3 Code", "open the Superdive thread", 12),
        ("Play some music", "Music", nil, nil),
        ("Next song", "Music", "play some music", 50),
        ("Find the email from Anna", "Mail", nil, nil),
        ("Open the first", "Mail", "find the email from Anna", 9),
        ("Reply that I'll be there at five", "Mail", "open the email from Anna", 15),
        ("I want to see my calendar", "Finder", nil, nil),
        ("I need the terminal", "Google Chrome", nil, nil),
        ("Let's go to the downloads folder", "Finder", nil, nil),
        ("Move it to the left", "Freeform", "draw a circle", 10),
        ("Okay now close it", "Notes", "open Notes", 22),
        ("Hello, can you hear me?", "Finder", nil, nil),
        ("Are you working?", "Finder", "open Notes", 30),
        ("Pull up the pricing page", "Google Chrome", nil, nil),
        ("Type hello world", "Notes", nil, nil),
        ("Select all", "Notes", nil, nil),
        ("Ava Safari", "Finder", nil, nil),
        ("Keri alla", "Safari", nil, nil),
        ("Pane see aken kinni", "Safari", nil, nil),
        ("Mis mul homme kalendris on?", "Finder", nil, nil),
        ("Mine tagasi", "Safari", "ava esimene tulemus", 10),
        ("Ei, see teine", "Google Chrome", "vajuta seadete nuppu", 8),
        ("Tee see suuremaks", "Freeform", "joonista ring", 12),
        ("Nüüd saada ära", "Mail", "kirjuta Annale et hilinen", 14),
        ("Kirjuta talle, et ma hilinen", "Mail", "ava Anna kiri", 14),
        ("Proovi uuesti", "Google Chrome", "ava seaded", 12),
        ("Joonista sinna kõrvale puu", "Freeform", "joonista maja", 20),
        ("Otsi üles viimane arve", "Mail", nil, nil),
        ("Okay, so can you now, uh, go to the settings and turn on dark mode", "Google Chrome", "open the dashboard", 15),
        ("Um, I want you to open the first thread there and check what it says", "T3 Code", "open T3 Code", 12),
        ("And then maybe write there that it should also fix the tests", "T3 Code", "open the last thread", 11),
        ("It's still loading, wait for it and then click on continue", "Google Chrome", "log in to the dashboard", 9),
        ("So let's draw like a big mountain and then a river going down from it", "Freeform", nil, nil),
        ("Go to the", "Google Chrome", "open the dashboard", 8),
        ("The button on the right", "Google Chrome", "click sign in", 7),
        ("On the left side", "Google Chrome", "click the menu", 6),
        ("Not there, below that", "Freeform", "draw a circle", 9),
        ("Faster", "Google Chrome", "scroll down", 5),
        ("Red", "Freeform", "change the colour of the circle", 6),
        ("Close", "Google Chrome", "open the pricing page", 20),
        ("Next", "Google Chrome", "open the first photo", 8),
        ("Refresh the page", "Google Chrome", nil, nil),
        ("Copy that link and paste it into Notes", "Google Chrome", nil, nil),
        ("Show me my downloads", "Finder", nil, nil),
        ("Summarize this page", "Safari", nil, nil),
        ("Who wrote this article?", "Safari", nil, nil),
        ("Is there anything new in my inbox?", "Mail", nil, nil),
        ("Remove the background", "Preview", nil, nil),
        ("I meant the other window", "Google Chrome", "switch to the other window", 8),
        ("No no no, undo that", "Freeform", "draw a house", 5),
        ("Why did you stop?", "Google Chrome", "find flights to Rome", 18),
        ("Finish the drawing", "Freeform", "draw a house", 40),
        ("Continue with the roof", "Freeform", "draw a house", 30),
        ("Can you hear me now?", "Google Chrome", "open the dashboard", 25),
        ("Turn the volume up", "Music", nil, nil),
        ("Search for best running shoes", "Google Chrome", nil, nil),
        ("Fill in the form with my details", "Google Chrome", nil, nil),
        ("Buy the cheaper one", "Google Chrome", "find running shoes", 25),
        ("Tee uus kaust", "Finder", nil, nil),
        ("Saada see Annale", "Mail", "kirjuta kiri", 12),
        ("Näita mulle pilte eilsest", "Photos", nil, nil),
        ("Kustuta see ära", "Notes", "ava viimane märge", 10),
        ("Vasakule", "Freeform", "liiguta ringi", 6),
        ("Otsi Google'ist Tallinna ilm", "Google Chrome", nil, nil),
        ("Mis siin kirjas on?", "Safari", nil, nil),
        ("Pane muusika mängima", "Music", nil, nil),
        ("Kliki sellele nupule", "Google Chrome", nil, nil),
        ("Veel natuke", "Safari", "keri alla", 5),
    ]

    /// Said in the room, on the phone or by a video, also just after a task.
    static let sideTalk: [Said] = [
        ("What time is dinner?", "Safari", nil, nil),
        ("Yeah, I'll call you back in five minutes", "Safari", nil, nil),
        ("Honey, can you grab the mail on your way in?", "Notes", nil, nil),
        ("Welcome back to the channel, today we're unboxing the new MacBook", "Safari", nil, nil),
        ("The Federal Reserve announced today that interest rates will remain unchanged", "Safari", nil, nil),
        ("Thanks for watching, and don't forget to subscribe", "Safari", "play the next video", 10),
        ("Did you feed the cat this morning?", "Notes", "open Notes", 12),
        ("Okay so the next slide is about revenue", "Keynote", nil, nil),
        ("Honey, can you grab the mail on your way in?", "Safari", "find flights to Rome", 15),
        ("Yeah, I'll call you back in five minutes", "Mail", "reply to Anna's email", 18),
        ("What time is dinner?", "Google Chrome", "open the dashboard", 20),
        ("I'm so tired today", "Google Chrome", "open the dashboard", 20),
        ("Hmm, interesting", "Google Chrome", "open the first result", 10),
        ("Where did I put my glasses", "Finder", "open Notes", 25),
        ("Mom, look what I made", "Freeform", "draw a house", 15),
        ("Put your shoes on, we're leaving", "Google Chrome", "open the dashboard", 12),
        ("He scored in the last minute, unbelievable", "Safari", "open YouTube", 30),
        ("And that's why I moved to Lisbon", "Safari", "open YouTube", 40),
        ("Yeah yeah, no problem", "T3 Code", "open the last thread", 9),
        ("No, I already told him that", "T3 Code", "open the last thread", 14),
        ("See you tomorrow then", "Google Chrome", nil, nil),
        ("How was school?", "Google Chrome", "open the dashboard", 15),
        ("Come here, dinner is ready", "Freeform", "draw a house", 10),
        ("In today's episode we talk about how to raise money", "Safari", nil, nil),
        ("Press the button on the remote, it's next to you", "Safari", "open Netflix", 20),
        ("Can you turn the TV down please", "Safari", nil, nil),
        ("I think we should push the launch to next week", "T3 Code", "open the last thread", 30),
        ("So basically what happened was the guy just left", "Safari", nil, nil),
        ("Kus mu telefon on?", "Google Chrome", "ava seaded", 15),
        ("Ma helistan sulle hiljem tagasi", "Mail", "ava postkast", 12),
        ("Tule sööma", "Google Chrome", nil, nil),
        ("Kas sa kassi söötsid ära?", "Notes", "ava Notes", 15),
        ("Tere tulemast tagasi meie kanalile", "Safari", nil, nil),
        ("Ma olen nii väsinud täna", "Google Chrome", "ava seaded", 20),
        ("Pane jope selga, me hakkame minema", "Safari", "ava uus aken", 10),
        ("Jah, homme sobib küll", "T3 Code", nil, nil),
        ("Can you pass me the salt?", "Google Chrome", "open the dashboard", 12),
        ("Good boy, sit", "Google Chrome", "open the dashboard", 20),
        ("Alright, talk to you later, bye", "Google Chrome", nil, nil),
        ("Yes hello, this is him speaking", "Mail", "open my inbox", 14),
        ("Could you close the door behind you?", "Google Chrome", "open the pricing page", 10),
        ("Open the window, it's hot in here", "Safari", "open a new window", 12),
        ("Oh my god, that's crazy", "Safari", "open YouTube", 15),
        ("What are we having for lunch?", "T3 Code", "open the last thread", 20),
        ("According to the latest polls the race is very close", "Safari", nil, nil),
        ("Hit that like button and share this with your friends", "Safari", "open YouTube", 30),
        ("First you chop the onions and put them in the pan", "Safari", "find a pasta recipe", 25),
        ("She said she would come on Friday", "Google Chrome", nil, nil),
        ("I have to remember to call the bank", "Google Chrome", "open the dashboard", 18),
        ("Where's my charger", "Finder", "open Notes", 16),
        ("Kids, stop fighting", "Freeform", "draw a house", 9),
        ("We could meet on Tuesday if that works for you", "T3 Code", nil, nil),
        ("Mhm, yeah, exactly", "T3 Code", "open the last thread", 9),
        ("Let me think", "Google Chrome", "open the dashboard", 10),
        ("Two one, what a game", "Safari", "open YouTube", 40),
        ("Do you want coffee or tea?", "Google Chrome", "open the pricing page", 12),
        ("Kas sa tahad kohvi?", "Google Chrome", "ava seaded", 12),
        ("Pane uks kinni", "Google Chrome", "ava seaded", 14),
        ("Mine magama, kell on palju", "Safari", nil, nil),
        ("Aitäh, nägemist", "Mail", nil, nil),
        ("Ma ei tea, vaatame homme", "T3 Code", "ava viimane lõim", 15),
        ("Issand kui ilus", "Safari", "ava YouTube", 20),
        ("Eile oli meil väga tore õhtu", "Safari", nil, nil),
        ("Kas lapsed on juba kodus?", "Google Chrome", nil, nil),
    ]

    @Test func followUpsAndFragmentsAreTakenAndSideTalkIsNot() async throws {
        let reflexes = await reflexes(key: try keys.require(.jev))
        func taken(_ all: [Said]) async throws -> [(said: Said, probability: Double, taken: Bool)] {
            var answers: [(Said, Double, Bool)] = []
            for start in stride(from: 0, to: all.count, by: 8) {
                answers += try await withThrowingTaskGroup(of: (Int, Double, Bool).self) { group in
                    for index in start..<min(start + 8, all.count) {
                        let said = all[index]
                        let context = AddressContext(utterance: said.words, frontmostApp: said.app, lastRequest: said.last,
                                                     secondsSinceLastCommand: said.since)
                        group.addTask {
                            let probability = try await reflexes.addressed(context).probability
                            return (index, probability, AddressPolicy.isAddressed(probability, context: context))
                        }
                    }
                    return try await group.reduce(into: []) { $0.append((all[$1.0], $1.1, $1.2)) }
                }
            }
            return answers
        }
        let commands = try await taken(Self.commands), sideTalk = try await taken(Self.sideTalk)
        // For choosing the bar again when Jev changes.
        if ProcessInfo.processInfo.environment["SUPERDIVE_JEV_ALL"] == "1" {
            for (kind, all) in [("command", commands), ("side", sideTalk)] { for one in all { print(String(format: "ALL %@ %.3f %@", kind, one.probability, one.said.words)) } }
        }
        let ignored = commands.filter { !$0.taken }, acted = sideTalk.filter(\.taken)
        for miss in ignored + acted { print(String(format: "── BAD p=%.2f \"%@\"", miss.probability, miss.said.words)) }
        print("── commands ignored: \(ignored.count)/\(Self.commands.count), side talk taken: \(acted.count)/\(Self.sideTalk.count)")
        #expect(ignored.count <= Self.commands.count / 12)
        #expect(acted.count <= Self.sideTalk.count / 20)
    }

    /// Sentences that agents wrote and labelled without knowing the limits: at home, at work and on calls. Not for choosing
    /// limits on: then they no longer tell whether those hold.
    @Test func freshSentencesAreJudgedAsTheyWereMeant() async throws {
        let reflexes = await reflexes(key: try keys.require(.jev))
        // A sentence with the name in front isn't asked about.
        let asked = OpenMicSentence.fresh.filter { WakePhrase.request(in: $0.words) == nil }
        var answers: [(OpenMicSentence, Double, Bool)] = []
        for start in stride(from: 0, to: asked.count, by: 8) {
            answers += try await withThrowingTaskGroup(of: (Int, Double, Bool).self) { group in
                for index in start..<min(start + 8, asked.count) {
                    let said = asked[index]
                    let context = AddressContext(utterance: said.words, frontmostApp: said.app, activeTask: said.task, lastRequest: said.last,
                                                 secondsSinceLastCommand: said.since, inCall: said.inCall)
                    group.addTask {
                        let probability = try await reflexes.addressed(context).probability
                        return (index, probability, AddressPolicy.isAddressed(probability, context: context))
                    }
                }
                return try await group.reduce(into: []) { $0.append((asked[$1.0], $1.1, $1.2)) }
            }
        }
        let meant = answers.filter(\.0.isMeant), others = answers.filter { !$0.0.isMeant }
        let ignored = meant.filter { !$0.2 }, taken = others.filter(\.2)
        for miss in ignored + taken { print(String(format: "── BAD p=%.2f \"%@\"%@", miss.1, miss.0.words, miss.0.inCall ? " (call)" : miss.0.task == nil ? "" : " (task)")) }
        print("── fresh: commands ignored \(ignored.count)/\(meant.count), side talk taken \(taken.count)/\(others.count)")
        #expect(ignored.count * 20 <= meant.count)
        #expect(taken.count * 8 <= others.count)
    }

    /// "Resume" to a paused task, with nothing else said, is the user far more often than not; right after side talk, or
    /// on a call, it may be meant for the others, and only a certain Jev lets it through.
    @Test func aBareResumeIsTakenAndOneAmidSideTalkOnlyWhenCertain() async throws {
        let reflexes = await reflexes(key: try keys.require(.jev))
        var ignored: [String] = []
        for words in ["Resume", "Continue", "Go ahead", "Keep going", "Carry on", "Jätka", "Jätka palun"] {
            for (amidSideTalk, inCall) in [(false, false), (true, false), (false, true)] {
                let context = AddressContext(utterance: words, frontmostApp: inCall ? "zoom.us" : "Mail",
                                             frontmostBundleID: inCall ? "us.zoom.xos" : "com.apple.mail",
                                             activeTask: "reply to Anna's email", secondsSinceLastCommand: 20,
                                             inCall: inCall, resumesTask: true, amidSideTalk: amidSideTalk)
                let answer = try await reflexes.addressed(context)
                let taken = AddressPolicy.isAddressed(answer.probability, context: context)
                print(String(format: "── resume %@ p=%.2f (bar %.2f) %4.0f ms  %@ \"%@\"", taken ? "taken  " : "ignored",
                             answer.probability, AddressPolicy.threshold(for: context), Self.ms(answer.latency),
                             inCall ? "on a call " : amidSideTalk ? "side talk " : "quiet room", words))
                if !taken, !amidSideTalk, !inCall { ignored.append(words) }
            }
        }
        #expect(ignored.isEmpty, "said in a quiet room to a paused task")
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
