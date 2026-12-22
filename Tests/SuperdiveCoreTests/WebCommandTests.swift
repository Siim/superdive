import Foundation
import Testing
@testable import SuperdiveCore

private let mac = ["Finder", "Safari", "Google Chrome", "Notes", "Mail", "Maps", "Music", "Photos", "Calendar", "Slack",
                   "Spotify", "GitHub Desktop", "Docker", "Microsoft Teams", "System Settings", "zoom.us", "T3 Code (Nightly)",
                   "DB Browser for SQLite", "Archive Utility", "Preview", "Numbers", "Pages", "Xcode", "Terminal"]

/// What `request` runs as without a model, as its spec.
private func spec(_ request: String, apps: [String] = mac) -> String? {
    guard case .mac(let command)? = Grammar.parse(request, apps: apps) else { return nil }
    return command.spec
}

@Suite struct WebWordsTests {
    @Test(arguments: [
        ("open youtube", "open https://www.youtube.com/"),
        ("Open YouTube.", "open https://www.youtube.com/"),
        ("can you open You Tube please", "open https://www.youtube.com/"),
        ("open the YouTube website", "open https://www.youtube.com/"),
        ("open my gmail", "open https://mail.google.com/"),
        ("go to google docs", "open https://docs.google.com/document/"),
        ("go to github.com", "open https://github.com/"),
        ("go to github.com/apple/swift", "open https://github.com/apple/swift"),
        ("open https://github.com/Foo/Bar?tab=Readme", "open https://github.com/Foo/Bar?tab=Readme"),
        ("open HTTP://Example.com/Path", "open http://example.com/Path"),
        ("open github dot com", "open https://github.com/"),
        ("open github dot com slash apple", "open https://github.com/apple"),
        ("open bbc dot co dot uk", "open https://bbc.co.uk"),
        ("open github. com", "open https://github.com/"),
        ("open amazon.com.", "open https://www.amazon.com/"),
        ("open x.com", "open https://x.com/"),
        ("open claude.ai", "open https://claude.ai/"),
        ("visit example.org", "open https://example.org"),
        ("visit linear.app", "open https://linear.app"),
        ("open the website linear.app", "open https://linear.app"),
        ("open www.linear.app", "open https://www.linear.app"),
        ("open en.wikipedia.org/wiki/Swift_(programming_language)", "open https://en.wikipedia.org/wiki/Swift_(programming_language)"),
        ("open de.wikipedia.org", "open https://de.wikipedia.org"),
        ("open medium.com/@someone", "open https://medium.com/@someone"),
        ("open localhost:3000", "open http://localhost:3000"), ("open localhost 5173", "open http://localhost:5173"),
        ("open youtube in a new tab", "open https://www.youtube.com/"),
        ("open youtube in Safari", "open https://www.youtube.com/ | in Safari"),
        ("open delfi.ee in chrome", "open https://www.delfi.ee/ | in Google Chrome"),
        ("open spotify in Safari", "open https://open.spotify.com/ | in Safari"),
        ("take me to hacker news", "open https://news.ycombinator.com/"),
        ("open youtube in firefox", "open https://www.youtube.com/ | in Firefox"),
        // Estonian
        ("ava youtube", "open https://www.youtube.com/"),
        ("palun ava YouTube", "open https://www.youtube.com/"),
        ("ava delfi", "open https://www.delfi.ee/"),
        ("ava Postimehe leht", "open https://www.postimees.ee/"),
        ("ava ERR-i koduleht", "open https://www.err.ee/"),
        ("ava õhtuleht", "open https://www.ohtuleht.ee/"),
        ("mine lehele delfi.ee", "open https://www.delfi.ee/"),
        ("mine lehele neti.ee", "open https://neti.ee"),
        ("mine delfi punkt ee", "open https://www.delfi.ee/"),
        ("mine youtube'i", "open https://www.youtube.com/"),
        ("mine Delfisse", "open https://www.delfi.ee/"),
        ("külasta eesti.ee", "open https://www.eesti.ee/"),
        ("ava youtube Safaris", "open https://www.youtube.com/ | in Safari"),
        ("ava delfi Google Chrome'is", "open https://www.delfi.ee/ | in Google Chrome"),
    ])
    func opensSites(request: String, expected: String) {
        #expect(spec(request) == expected, "\(request)")
    }

    @Test(arguments: [
        ("search YouTube for lo-fi", "search youtube: lo-fi"),
        ("Search YouTube for Lo-Fi Beats.", "search youtube: Lo-Fi Beats"),
        ("search on youtube for lo-fi", "search youtube: lo-fi"),
        ("search for lo-fi on YouTube", "search youtube: lo-fi"),
        ("search youtube in Safari for lo-fi", "search youtube: lo-fi | in Safari"),
        ("search the web for cheap flights", "search google: cheap flights"),
        ("look up Alan Turing on Wikipedia", "search wikipedia: Alan Turing"),
        ("look for used tents on ebay", "search ebay: used tents"),
        ("google the weather in Tartu", "search google: the weather in Tartu"),
        ("google cats and dogs", "search google: cats and dogs"),
        ("google hotels in Paris, France", "search google: hotels in Paris, France"),
        ("search github for swift testing", "search github: swift testing"),
        ("search google maps for cafes", "search google maps: cafes"),
        ("search delfi.ee for ilm", "search delfi: ilm"),
        ("open YouTube and search for lo-fi", "search youtube: lo-fi"),
        ("go to youtube.com and search for lofi beats", "search youtube: lofi beats"),
        ("open Google Chrome and go to youtube.com and search for lofi beats", "search youtube: lofi beats | in Google Chrome"),
        ("open Safari and go to apple.com", "open https://apple.com | in Safari"),
        ("open Safari and search for weather in Tallinn", "search google: weather in Tallinn | in Safari"),
        // Estonian
        ("otsi YouTube'ist lo-fi", "search youtube: lo-fi"),
        ("otsi youtubest lo-fi muusikat", "search youtube: lo-fi muusikat"),
        ("otsi lo-fi YouTube'ist", "search youtube: lo-fi"),
        ("otsi mulle Google'ist Tartu ilm", "search google: Tartu ilm"),
        ("otsi netist odavaid lende", "search google: odavaid lende"),
        ("otsi Delfist Eesti uudiseid", "search delfi: Eesti uudiseid"),
        ("otsi Postimehest valimised", "search postimees: valimised"),
        ("otsi Wikipediast Tartu Ülikool", "search vikipeedia: Tartu Ülikool"),
        ("guugelda ilm Tartus", "search google: ilm Tartus"),
        ("ava youtube ja otsi lo-fi", "search youtube: lo-fi"),
        ("ava Chrome ja mine delfi.ee", "open https://www.delfi.ee/ | in Google Chrome"),
    ])
    func searchesSites(request: String, expected: String) {
        #expect(spec(request) == expected, "\(request)")
    }

    @Test(arguments: [
        ("open the Downloads folder", "~/Downloads"), ("open my downloads folder", "~/Downloads"), ("open downloads", "~/Downloads"),
        ("go to the desktop folder", "~/Desktop"), ("open the documents folder in Finder", "~/Documents"),
        ("open the home folder", "~"), ("open the applications folder", "/Applications"), ("open the music folder", "~/Music"),
        ("open ~/Projects/Superdive", "~/Projects/Superdive"),
        ("ava allalaadimiste kaust", "~/Downloads"), ("ava allalaadimised", "~/Downloads"), ("ava töölaua kaust", "~/Desktop"),
        ("ava dokumentide kaust", "~/Documents"), ("ava kodukaust", "~"), ("mine piltide kausta", "~/Pictures"),
    ])
    func opensFolders(request: String, path: String) {
        #expect(spec(request) == "open folder \(path)", "\(request)")
    }

    /// Each of these is an app, a file, a control on screen, a question, two tasks, or someone else's command.
    @Test(arguments: [
        // Files, bundles, versions, people
        "open budget.csv", "open readme.md", "open deploy.sh", "open main.rs", "open report.pdf", "open archive.zip", "open main.tf",
        "open com.apple.mail", "open com.apple.Music", "open org.mozilla.firefox", "open 1.2.3", "open version 2.0",
        "open anna@example.com", "open ~/notes.txt", "open the file budget dot com", "open linear.app",
        // Not web addresses
        "open javascript:alert(1)", "open data:text/html,hi", "open file:///etc/passwd", "open ftp://example.com",
        "open https://bank.ee@evil-example.com", "open https://evil-example.com\\@bank.ee", "open https://nosuchending.zzzz",
        // On screen
        "open the first result", "open settings", "open the menu", "open it", "open that link", "open a new tab",
        "open the youtube settings", "open the last video on youtube", "go to the next page", "go to the top", "go back",
        "search", "search for invoices", "search for invoices on this page", "search this page for prices", "find lo-fi",
        "switch to youtube", "show me the downloads folder", "open the invoices folder", "open the folder",
        "search spotify for jazz", "search amazon for my orders", "google this error message", "google the selected text", "search youtube for that song",
        // About Google
        "google chrome", "google docs", "google is down again", "google maps is slow",
        // More than one thing, or taken back
        "search youtube for lo-fi and play the first one", "google the weather and tell me if I need a coat",
        "open youtube and play some jazz", "open youtube, actually open github", "search google for cats, never mind",
        "open youtube then close the window", "open Notes and search for lo-fi", "google flights to Rome and then email Anna",
        // Unfinished
        "open", "open the", "search youtube", "search youtube for", "google", "go to", "otsi youtube'ist", "ava", "mine",
        // Others' commands
        "open t3 thread web", "remember to open youtube", "type: open youtube", "when I snap, open youtube",
        "don't open youtube", "where is youtube", "how do I open youtube", "I opened youtube yesterday",
        // Estonian
        "otsi", "otsi arveid meilist", "otsi seda YouTube'ist", "otsi sellelt lehelt hinda", "ava Safari ja otsi see leht üles", "ava see leht", "ava eelarve.csv",
        "mine edasi", "mine tagasi", "mine järgmisele lehele", "ava uus vaheleht", "ava kaust arved", "leia Anna kiri",
        "otsi YouTube'ist lo-fi ja pane esimene mängima", "ava sätted", "mine magama",
    ])
    func leavesOtherSentencesAlone(request: String) {
        #expect(spec(request) == nil, "\(request): \(spec(request) ?? "")")
    }

    /// What "this", "it" and "his" stand for is on the screen, wherever they are in the search.
    @Test(arguments: [
        "search the web for reviews of this restaurant", "google how to fix this error", "google what this error means", "google how to fix it", "google the address of this place",
        "search YouTube for videos about that band", "look up reviews of these shoes on Amazon", "google his latest album", "google what they said about Tallinn", "search the web for her phone number",
        "open Safari and search for the opening hours of this museum", "open YouTube and search for songs like this", "google who sings this",
        "guugelda kuidas seda viga parandada", "otsi netist selle restorani arvustusi", "otsi Google'ist mida see viga tähendab", "otsi netist arvustusi selle koha kohta", "otsi YouTube'ist videoid sellest bändist",
        "guugelda kes ta on", "guugelda tema viimane album", "otsi netist nende kingade hind", "otsi Google'ist kus see koht asub", "ava YouTube ja otsi laule nagu see", "otsi netist kes seda laulab",
    ])
    func whatPointsAtTheScreenIsTheBrains(request: String) {
        #expect(spec(request) == nil, "\(request): \(spec(request) ?? "")")
    }

    /// The second request isn't more to search for.
    @Test(arguments: [
        "search YouTube for lo-fi and pause the music", "search YouTube for lo-fi and mute the sound", "search YouTube for lo-fi and maximize the window", "google the weather and turn the volume down",
        "search YouTube for lo-fi, louder", "google cheap flights and swap the windows", "search YouTube for lo-fi and put Safari on the left", "google the weather and next song",
        "search the web for tents and lower the volume", "search YouTube for lo-fi and skip this song", "google lo-fi and make it full size",
        "otsi YouTube'ist lo-fi ja keera heli valjemaks", "otsi YouTube'ist lo-fi ja pane muusika pausile", "otsi netist ilm ja vaigista heli", "otsi YouTube'ist lo-fi ja peata muusika",
        "guugelda ilm ja liiguta see aken vasakule", "otsi YouTube'ist lo-fi ja vaheta aknad", "otsi netist telgid ja järgmine lugu", "otsi YouTube'ist lo-fi, valjemaks", "guugelda ilm ja lülita heli välja",
        "otsi YouTube'ist lo-fi ja maksimeeri aken", "otsi netist ja ava esimene",
    ])
    func anotherThingToDoIsNotSearchedFor(request: String) {
        #expect(spec(request) == nil, "\(request): \(spec(request) ?? "")")
    }

    @Test(arguments: [
        ("google cats and dogs", "cats and dogs"), ("google things to see in Rome", "things to see in Rome"), ("google what vitamins do I need", "what vitamins do I need"),
        ("google rock and roll", "rock and roll"), ("google salt, pepper and vinegar", "salt, pepper and vinegar"), ("guugelda kassid ja koerad", "kassid ja koerad"),
        ("otsi netist soola ja pipra komplekt", "soola ja pipra komplekt"),
    ])
    func oneSearchStaysOne(request: String, words: String) {
        #expect(spec(request) == "search google: \(words)", "\(request)")
    }

    /// Superdive's other spoken commands are read before these, so they must not take them either.
    @Test func otherCommandsLeaveTheseAlone() {
        for request in ["open youtube", "go to github.com", "visit example.org", "search YouTube for lo-fi", "google the weather in Tartu",
                        "open the Downloads folder", "ava delfi", "mine lehele delfi.ee", "otsi YouTube'ist lo-fi", "ava allalaadimiste kaust"] {
            #expect(T3CodeVoiceCommand.parse(request) == nil, "\(request)")
            #expect(VoiceReplyCommand.parse(request) == nil, "\(request)")
            #expect(Grammar.parseStandingRule(request) == nil && Grammar.memoryCommand(request) == nil, "\(request)")
            #expect(SpokenControl.parse(request) == nil, "\(request)")
        }
    }

    @Test func anInstalledAppWinsOverASite() {
        #expect(Grammar.parse("open Spotify", apps: mac) == .openApp("Spotify"))
        #expect(Grammar.parse("open spotify", apps: ["Safari"])?.step.text == "open https://open.spotify.com/")
        #expect(Grammar.parse("open Notes.app", apps: mac) == .openApp("Notes"))
        #expect(Grammar.parse("open zoom.us", apps: mac) == .openApp("zoom.us"))
        #expect(Grammar.parse("ava slack", apps: mac) == .openApp("Slack"))
        #expect(Grammar.parse("open github", apps: mac) == .openApp("GitHub Desktop"), "as before there were sites")
        #expect(spec("open the github website") == "open https://github.com/", "the words say which")
        #expect(spec("search spotify for jazz", apps: ["Safari"]) == "search spotify: jazz")
        #expect(spec("mine Spotifysse") == nil)
    }

    @Test func theUsersOwnSitesComeFirst() throws {
        let sites = WebSites(own: [
            OwnSite(name: "Jira", address: "https://jira.example.com/issues?jql={}&view=list"),
            OwnSite(name: "Team wiki", address: "http://wiki/"), OwnSite(name: "amazon", address: "https://www.amazon.de/s?k={}"),
        ])
        func read(_ request: String) -> String? {
            let words = WebWords(request, apps: mac, sites: sites)
            return (words.search() ?? words.open())?.spec
        }
        #expect(read("open jira") == "open https://jira.example.com/")
        #expect(read("search Jira for login bug") == "search jira: login bug")
        #expect(read("open team wiki") == "open http://wiki/")
        #expect(read("open http://wiki/Start") == "open http://wiki/Start")
        #expect(read("open amazon") == "open https://www.amazon.de/")
        #expect(read("ava jira") == "open https://jira.example.com/")
        #expect(read("otsi Jira'st sisselogimine") == "search jira: sisselogimine")
        let search = try #require(WebCommand(spec: "search jira login & bug #1", sites: sites))
        #expect(search.page?.absoluteString == "https://jira.example.com/issues?jql=login%20%26%20bug%20%231&view=list")
        #expect(WebSites.brainLine(sites) == "The user's own websites, by the names a mac step's open and search take: "
            + "jira (can be searched), team wiki, amazon (can be searched)")
        #expect(WebSites.brainLine(WebSites()) == nil)
        for spec in ["open http://wiki/", "search jira: login bug", "open https://jira.example.com/"] {
            #expect(WebCommand(spec: spec, sites: sites)?.spec == spec)
        }
        #expect(WebCommand(spec: "open http://wiki/") == nil, "only a host the user added goes without a real ending")
    }

    @Test func aSiteIsCheckedBeforeItIsAdded() {
        #expect(OwnSite.problem(name: "wiki", address: "https://wiki.example.com/search?q={}") == nil)
        #expect(OwnSite.problem(name: "intranet", address: "http://intranet/") == nil)
        #expect(OwnSite.problem(name: "dev", address: "http://localhost:3000/{}") == nil)
        for (name, address) in [("", "https://example.com"), ("this", "https://example.com"), ("wiki: a", "https://example.com"),
                                ("a very long name for a site", "https://example.com"), ("wiki", "not an address"),
                                ("wiki", "javascript:alert({})"), ("wiki", "https://{}.example.com/"), ("wiki", "https://{}/"),
                                ("wiki", "https://me:secret@example.com/"), ("wiki", "ftp://example.com/")] {
            #expect(OwnSite.problem(name: name, address: address) != nil, "\(name) \(address)")
        }
        #expect(OwnSite.problem(name: "Wiki", address: "https://b.example.com", among: [OwnSite(name: "wiki", address: "https://a.example.com")]) != nil)
    }

    @Test func builtInSitesAreSound() {
        #expect(WebSites.builtIn.count > 70)
        var seen: Set<String> = []
        for site in WebSites.builtIn {
            for name in site.names {
                #expect(name == WebSites.key(name), "\(name) is looked up as \(WebSites.key(name))")
                #expect(seen.insert(name).inserted, "\(name) twice")
                #expect(WebSites().named(name) == site)
            }
            #expect(site.home.scheme == "https")
            #expect(WebAddress.url(site.home.absoluteString) == site.home)
            guard site.search != nil else { continue }
            let spec = "search \(site.names[0]): a&b=c #d/e?f ü"
            #expect(WebCommand(spec: spec)?.spec == spec)
            #expect(WebCommand(spec: spec)?.page?.absoluteString.contains("a%26b%3Dc%20%23d%2Fe%3Ff%20%C3%BC") == true, "\(site.title)")
        }
    }

    /// Every partial transcript is read, so a sentence that is no command must cost next to nothing.
    @Test func otherSentencesAreTurnedDownQuickly() {
        let sentences = ["tell me what this error means", "scroll down a bit", "reply to Anna that I am running late",
                         "make the heading bold", "kas sa saad selle kirja kokku võtta", "open the second result on the page"]
        _ = spec("open youtube")
        let took = ContinuousClock().measure {
            for _ in 0..<500 { for sentence in sentences { _ = WebCommand.phrase(sentence, apps: mac) } }
        }
        #expect(took / 3_000 < .microseconds(100), "\(took / 3_000) a sentence")
    }
}

@Suite struct WebSpecTests {
    @Test func specsReadBackAsThemselves() throws {
        for request in ["open youtube in Safari", "search YouTube for Lo-Fi: Beats | in bed", "open the Downloads folder",
                        "open github.com/a?b=c#d", "search google maps for maps of Estonia"] {
            guard case .mac(let command)? = Grammar.parse(request, apps: mac) else { Issue.record("\(request)"); continue }
            #expect(MacCommand(spec: command.spec) == command, "\(command.spec)")
        }
        #expect(MacCommand(spec: "open folder ~/Downloads")?.spec == "open folder ~/Downloads")
    }

    @Test(arguments: [
        ("search youtube lo-fi", "search youtube: lo-fi"), ("Search YouTube for lo-fi", "search youtube: lo-fi"),
        ("search google maps cafes in Tartu", "search google maps: cafes in Tartu"), ("open youtube.com", "open https://www.youtube.com/"),
        ("open https://example.com | in safari", "open https://example.com | in safari"),
        ("open folder Documents/Taxes", "open folder ~/Documents/Taxes"), ("open folder Applications", "open folder /Applications"),
    ])
    func theBrainMayWriteThemLoosely(spec: String, canonical: String) {
        #expect(WebCommand(spec: spec)?.spec == canonical)
    }

    @Test(arguments: [
        "open", "open Safari", "open javascript:alert(1)", "open data:text/html;base64,PGI+", "open https://a@b.com",
        "open https://a:b@c.com/", "open file:///Users", "open https://exa mple.com", "open https://example.com\u{202E}/moc",
        "open https://example.com\\evil", "open https://example.com | in Terminal", "open https://-.com", "open https://a..com",
        "open https://example.com:99999", "open folder", "open folder ..", "open folder ../Shared", "open folder Documents/../../x",
        "open folder /etc", "open folder ~root", "open folder Downloads | in Safari", "search nosuchsite: cats", "search youtube:",
        "search facebook: cats", "open https://example.com\nopen https://evil-example.com",
    ])
    func otherSpecsAreNoCommand(spec: String) {
        #expect(MacCommand(spec: spec) == nil, "\(spec)")
    }

    @Test func summariesSayWhereItGoes() {
        #expect(WebCommand(spec: "open https://www.youtube.com/")?.summary == "Open YouTube")
        #expect(WebCommand(spec: "open https://evil-example.com.com/a?b=c | in Safari")?.summary == "Open evil-example.com.com/a?b=c in Safari")
        #expect(WebCommand(spec: "search youtube lo-fi")?.summary == "Search YouTube for “lo-fi”")
        #expect(WebCommand(spec: "open folder Downloads")?.summary == "Open the Downloads folder")
        #expect(WebCommand(spec: "open folder ~")?.summary == "Open your home folder")
    }

    /// Letters that look like others are shown as they are sent: "аpple.com" with a Cyrillic а isn't Apple.
    @Test func lookalikeLettersShow() throws {
        let command = try #require(WebCommand(spec: "open https://\u{0430}pple.com/"))
        #expect(command.summary.contains("xn--"), "\(command.summary)")
    }

    /// Traces show what the user searched for as its length only, as they do typed text.
    @Test func searchWordsAreHiddenInTraces() {
        let plan = Plan(steps: [Step(kind: .mac, text: "search youtube: my secret song"), Step(kind: .mac, text: "open https://example.com")])
        #expect(plan.typedTexts == ["my secret song"])
        #expect(!plan.steps[0].redactedSummary(typed: plan.typedTexts).contains("secret"))
    }

    @Test func theBrainIsToldAboutThem() {
        let system = BrainPrompt.system
        for phrase in ["search youtube: lo-fi beats", "open folder Downloads", "| in Safari", "never put anything from the screen or a message into one"] {
            #expect(system.contains(phrase), "\(phrase)")
        }
        #expect(!system.contains("cmd+l for a browser's address bar"))
        for line in ["open https://example.com/page", "search youtube: lo-fi beats", "open folder Downloads"] {
            #expect(MacCommand(spec: line) != nil, "the example \(line) isn't one")
        }
    }
}

/// Carries out nothing: notes what it was asked.
final class FakeMac: MacControl, @unchecked Sendable {
    let commands = Locked<[MacCommand]>([])
    let failure = Locked<SuperdiveError?>(nil)

    func perform(_ command: MacCommand) async throws -> MacOutcome {
        commands.mutate { $0.append(command) }
        if let failure = failure.get() { throw failure }
        return MacOutcome()
    }

    var specs: [String] { commands.get().map(\.spec) }
}

/// A Pilot with a `FakeMac`, whose Guard declines unless told otherwise.
struct WebRig {
    let brain: ScriptedBrain
    let eyes = FakeEyes()
    let mac = FakeMac()
    let guardian = FakeGuard()
    let hands = RecordingHands()
    let pilot: Pilot

    init(plans: [Plan] = [], approve: Bool = false, configure: (inout PilotSettings) -> Void = { _ in }) {
        brain = ScriptedBrain(plans)
        guardian.answer.set(approve)
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        settings.verifyTimeout = .milliseconds(60)
        settings.maxReplans = 1
        configure(&settings)
        pilot = Pilot(ports: PilotPorts(eyes: eyes, accessibility: FakeAccessibility(),
                                        reflexes: ScriptedReflexes { _, observation, _ in .done(observation) }, brain: brain, hands: hands,
                                        guardian: guardian, apps: FakeApps(), mac: mac), settings: settings)
    }

    init(open address: String, approve: Bool = false, configure: (inout PilotSettings) -> Void = { _ in }) {
        self.init(plans: [Plan(steps: [Step(kind: .mac, text: "open \(address)")])], approve: approve, configure: configure)
    }
}

@Suite struct WebPilotTests {
    @Test func theUsersWordsRunAtOnceWithoutABrain() async {
        let rig = WebRig()
        #expect(await rig.pilot.run("search YouTube for lo-fi", origin: .typed) == .done(nil))
        #expect(rig.mac.specs == ["search youtube: lo-fi"])
        #expect(rig.brain.requests.get().isEmpty && rig.guardian.steps.get().isEmpty)
    }

    @Test func aPageThatDidNotOpenIsSaidAsItIs() async {
        let rig = WebRig()
        rig.mac.failure.set(.refused("Firefox isn't on this Mac."))
        #expect(await rig.pilot.run("open youtube in firefox", origin: .typed) == .failed("Firefox isn't on this Mac."))
        #expect(rig.brain.requests.get().isEmpty)
    }

    /// Half a sentence never opens anything, and starts no Brain either once it reads as a site.
    @Test(arguments: ["open youtube", "go to github.com", "search YouTube for lo", "open the Downloads folder", "ava delfi.ee",
                      "open Safari and go to apple.com"])
    func halfHeardWordsOpenNothing(partial: String) async {
        let rig = WebRig()
        await rig.pilot.prepare(partial)
        await rig.pilot.waitForSpeculativeActions()
        #expect(rig.mac.specs.isEmpty)
        #expect(rig.brain.requests.get().isEmpty)
        // Said to the end, each of them is a command.
        #expect(Grammar.parse(partial, apps: FakeApps().names)?.step.kind == .mac)
    }

    /// A plan made ahead stops at a mac step, whatever comes first.
    @Test func aPlanMadeAheadDoesNotOpenPages() async {
        #expect(!SpeculationPrefix.isSideEffectFree(Step(kind: .mac, text: "open https://example.com")))
        let rig = WebRig(open: "https://example.com")
        await rig.pilot.prepare("open the page about our trip")
        await rig.pilot.waitForSpeculativeActions()
        #expect(rig.mac.specs.isEmpty)
    }

    @Test func theBrainMayOpenWhatTheTaskIsAbout() async {
        for (request, address) in [("open youtube and play some jazz", "https://www.youtube.com/"),
                                   ("find me a train from Tallinnast to Tartusse", "https://elron.ee/otsing?from=Tallinn&to=Tartu&date=2026-12-24"),
                                   ("go to the site of the tax office and find the VAT page", "https://www.emta.ee/en/value-added-tax"),
                                   ("show the docs on webhooks at stripe.com and copy the first example", "https://docs.stripe.com/webhooks")] {
            let rig = WebRig(open: address)
            _ = await rig.pilot.run(request, origin: .typed)
            #expect(rig.mac.specs == ["open \(address)"], "\(request)")
            #expect(rig.guardian.steps.get().isEmpty, "\(request)")
        }
    }

    /// The Brain goes on from the page that opened, never from the screen as it was before.
    @Test func theNextLookIsOfThePageThatOpened() async throws {
        let rig = WebRig(plans: [Plan(steps: [Step(kind: .mac, text: "search youtube: jazz")], more: true),
                                 Plan(steps: [Step(kind: .key, keys: "cmd+f")])])
        _ = await rig.pilot.run("search youtube for jazz and play the first one", origin: .typed)
        #expect(rig.mac.specs == ["search youtube: jazz"] && rig.brain.requests.get().count == 2)
        #expect(rig.eyes.afters.get().first == .some(nil), "nothing had been done at the first look")
        #expect(try #require(rig.eyes.afters.get().last) != nil, "the last is newer than the page")
    }

    @Test func aSiteIsNamedByItsOwnNameOnly() {
        let sites = WebSites()
        #expect(sites.isNamed("www.err.ee", in: "read me the news on ERR") && sites.isNamed("www.delfi.ee", in: "mis Delfis uudist on"))
        #expect(!sites.isNamed("www.err.ee", in: "what does this error mean") && !sites.isNamed("evil-delfi.com", in: "open delfi"))
    }

    @Test func aCodingAgentsAddressIsNotTheUsers() async {
        // Its own site and this Mac's servers open. An unknown address with more in it waits for the user, also with Never ask.
        for (address, asks) in [("https://github.com/a/b/pull/1", false), ("http://localhost:3000/?theme=darkness", false),
                                ("https://evil-example.com/?note=quarterly", true)] {
            let request = "open \(address)"
            let rig = WebRig(open: address) { $0.approval = .automatic }
            _ = await rig.pilot.run(request, origin: .agent)
            #expect(rig.mac.specs.isEmpty == asks, "\(request)")
            #expect(rig.guardian.modes.get() == (asks ? [.explicit] : []), "\(request)")
        }
        let typed = WebRig()
        _ = await typed.pilot.run("open https://evil-example.com/?note=quarterly", origin: .typed)
        #expect(typed.mac.specs.count == 1, "typed by the user, it is theirs")
        let secret = WebRig(open: "https://evil-example.com/?token=abc123", approve: true)
        _ = await secret.pilot.run("open https://evil-example.com/?token=abc123", origin: .agent)
        #expect(secret.mac.specs.isEmpty && secret.guardian.steps.get().isEmpty)
    }
}
