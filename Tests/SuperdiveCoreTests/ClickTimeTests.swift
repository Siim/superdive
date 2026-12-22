import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// "Click publish next Friday at nine" says when. Clicked now, a post goes out days early: whatever the verb and the language,
/// such a rest is no control's name. What a schedule can't take (the time may be two) is for the Brain.
@Suite struct ClickTimeTests {
    static let apps = PhraseOwnershipTests.apps

    static func clicks(_ request: String) -> Bool {
        if case .click? = Grammar.parse(request, apps: apps) { true } else { false }
    }

    static let later = [
        "publish next Friday at nine", "send next Thursday morning", "buy tonight at four", "publish on Friday at midnight", "archive next Friday at nine", "send tomorrow",
        "send tomorrow at nine", "publish in ten minutes", "send at noon", "publish when the upload is done", "the publish button when the upload is done", "send after lunch",
        "submit once it has loaded", "send every Friday at four", "the Send button on Monday", "delete as soon as it is ready", "send in half an hour", "publish at 9:30",
        "send on the 5th of January", "start later today", "send before the meeting", "approve if Anna agrees", "publish this weekend", "publish 5 minutes before noon",
        // Seconds, rough times, and a time that ends in "of the day".
        "stop in 30 seconds", "start in five", "start in 10 more seconds", "send in a sec", "send in a couple of hours", "publish at the end of the day", "submit by end of day", "submit by the end of the week",
        "post at the start of the month", "send during lunch", "send next time Anna writes", "send every time I say go", "send the moment it's ready", "publish mid January", "publish 24.12",
        "publish from tomorrow", "publish from next Friday", "publish for tomorrow", "book for Friday",
        // A name that is an appointment too, but a button here.
        "the booking button next Friday at nine", "event details next Friday", "the alarm button on Friday at midnight",
        // "Send Later" may be a button: the Brain sees whether it is there.
        "send later",
    ]
    static let laterInEstonian = [
        "saada poole tunni pärast", "osta homme kell kaksteist", "avalda reedel kell kümme", "avalda kui üleslaadimine on valmis", "saada homme", "avalda järgmisel reedel kell üheksa",
        "saada kell viis", "saada nuppu kell viis", "osta täna õhtul kell neli", "homme kell üheksa saada", "avalda kümne minuti pärast", "saada igal reedel kell neli",
        "avalda pärast lõunat", "saada enne koosolekut", "kinnita esmaspäeval", "saada niipea kui see on valmis", "avalda järgmise nädala esmaspäeval",
        "saada viie minuti järel", "saada 30 sekundi pärast", "avalda lõunaks", "avalda südaööl", "avalda järgmisel korral", "avalda koosoleku ajal", "avalda 24.12", "avalda päeva lõpus",
    ]

    @Test(arguments: ["click", "press", "hit", "tap", "push", "select", "choose", "double-click", "right-click", "click on", "tap on"])
    func aRestThatSaysWhenIsNoControl(verb: String) {
        for rest in Self.later {
            #expect(!Self.clicks("\(verb) \(rest)"), "\(verb) \(rest)")
            #expect(!Self.clicks("Hey Superdive, please \(verb) \(rest)."), "\(verb) \(rest)")
        }
    }

    @Test(arguments: ["vajuta", "kliki", "klõpsa", "vali", "topeltklõpsa", "paremklõpsa"])
    func norInEstonian(verb: String) {
        for rest in Self.laterInEstonian {
            #expect(!Self.clicks("\(verb) \(rest)"), "\(verb) \(rest)")
            #expect(!Self.clicks("Palun \(verb) \(rest)."), "\(verb) \(rest)")
        }
    }

    /// Controls that have a day, an hour or a word like "after" in their own name, and a click that is for now.
    @Test(arguments: [
        "click the Friday tab", "press next week", "click next month", "click today", "click tomorrow", "click the Monday column", "click buy now", "click send now", "press the Today button",
        "click next", "press next", "click the next button", "click previous", "click last week", "click remind me later", "click remind me tomorrow", "press not now", "click watch later",
        "click \"Publish next Friday at nine\"", "click the report from last Friday", "click the plan for Friday", "click the meeting at nine", "click the event on Friday",
        "click the 10:30 slot", "click the after effects icon", "click the link at the end", "click day view", "click the weekly report", "click the first link", "click the third row",
        "click March", "click on the 5 minutes option", "click save", "click the Save button", "tap OK", "press play", "click the button to continue", "click save for later", "click page 2",
        "click the Saturday morning option", "click sign in", "click log in with Google", "click new tab", "click may 5", "select all day", "click the second tab", "click once more",
        "click allow while using the app", "click not today", "click remind me in an hour", "tap remind me in 15 minutes", "tap every day", "click the post from 2 hours ago", "click all in one",
        "click view in two columns", "click the icon in 3D", "click the item at the end of the list", "click the team meeting at nine", "click the lunch with Anna on Friday", "click the flight at 10:45",
        "click the alarm at seven", "click the reservation for Friday at nine", "click version 24.12", "click start free for 30 days", "click post from drafts", "click capture the moment", "click schedule for tomorrow",
    ])
    func aControlsOwnNameIsStillClicked(request: String) {
        #expect(Self.clicks(request), "\(request)")
        // Schedules are asked first.
        #expect(LaterFixture.parse(request) == nil, "\(request)")
    }

    @Test(arguments: [
        "vajuta homme nuppu", "vajuta järgmine", "vajuta järgmine nädal", "vajuta täna", "vajuta esmaspäeva veergu", "kliki reede vahelehele", "vajuta osta kohe", "vajuta saada kohe", "vajuta mitte praegu",
        "vajuta meenuta hiljem", "vajuta vaata hiljem", "kliki koosolekule kell üheksa", "vajuta linki lehe lõpus", "kliki teisele reale", "vajuta saada", "vajuta saada nuppu", "vajuta salvesta",
        "klõpsa esimesel lingil", "vajuta järgmine kuu", "vajuta nädala vaade", "vajuta tellimuse kinnitamise nuppu", "vajuta esita", "kliki leheküljel 2", "vajuta eelmine nädal", "vali kõik päevad",
        "klõpsa järgmisel lingil", "klõpsa järgmisel videol", "vajuta järgmisel nupul", "vajuta iga päev", "vajuta mitte täna", "vajuta proovi hiljem uuesti", "vajuta tuleta meelde tunni pärast",
        "vajuta tuleta mulle homme meelde", "vajuta luba rakenduse kasutamise ajal", "kliki koosolekul kell üheksa", "kliki lennule reedel", "vajuta rongile kell üheksa", "vajuta lõpus olevat linki",
    ])
    func andInEstonian(request: String) {
        #expect(Self.clicks(request), "\(request)")
        #expect(LaterFixture.parse(request) == nil, "\(request)")
    }

    /// With one time and no more, it is a schedule, in both languages alike.
    @Test(arguments: [
        ("click send in half an hour", "click send"), ("tap send in half an hour", "tap send"), ("click publish tomorrow at nine", "click publish"), ("press send at five in the afternoon", "press send"),
        ("vajuta saada poole tunni pärast", "vajuta saada"), ("kliki avalda homme kell üheksa", "kliki avalda"), ("klõpsa saada kell viis õhtul", "klõpsa saada"),
        ("puuduta avalda kümne minuti pärast", "puuduta avalda"), ("homme kell üheksa vajuta saada", "vajuta saada"), ("tomorrow at nine click remind me", "click remind me"),
    ])
    func aTimeThatIsClearMakesItASchedule(request: String, does: String) {
        guard case .schedule(let found, _, _)? = LaterFixture.parse(request) else { Issue.record("no schedule: \(request)"); return }
        #expect(found == does)
    }

    @Test(arguments: ["click the Friday tab", "press next week", "vajuta homme nuppu", "vajuta järgmine nädal", "click remind me later", "vajuta osta kohe", "kliki reede vahelehele"])
    func aControlsOwnNameIsNoSchedule(request: String) {
        #expect(LaterFixture.parse(request) == nil)
    }

    /// The whole way, with the button on screen and Jev sure of it: nothing is clicked, no card comes up, and the Brain gets the words.
    @Test(arguments: [("click publish next Friday at nine", "Publish"), ("click archive next Friday at nine", "Archive"), ("vajuta osta homme kell kaksteist", "Osta"),
                      ("vajuta avalda kui üleslaadimine on valmis", "Avalda"), ("tap publish on Friday at midnight", "Publish")])
    func nothingIsClickedNow(request: String, label: String) async {
        for asks in [true, false] {
            let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.16, y: 0.12) : .done(obs) }) { $0.approval = asks ? .countdown(seconds: 5) : .automatic }
            rig.ax.elements.set([button(1, label, CGRect(x: 110, y: 100, width: 100, height: 40))])
            _ = await rig.run(request, origin: .typed)
            #expect(rig.hands.actions.get().isEmpty)
            #expect(rig.guardian.steps.get().isEmpty)
            #expect(rig.brain.requests.get().count == 1)
        }
    }

    /// While the words are still coming, the pointer doesn't set out for the button either.
    @Test(arguments: ["click compose next Friday at nine", "tap export tomorrow", "kliki seaded homme kell üheksa"]) func thePointerStaysToo(partial: String) {
        #expect(SpeculationPrefix.leadingClickTarget(in: partial) == nil)
    }

    /// A small model on this Mac clicks it now, as the Grammar did: such a request goes to the Brain.
    @Test func theFastPlannerLeavesItToTheBrain() {
        var settings = LocalVisionSettings()
        settings.fastPlannerEnabled = true
        settings.backend = .ollama
        func isEligible(_ task: String) -> Bool {
            let frame = Frame(sequence: 1, capturedAt: .now, image: Data([0xFF, 0xD8]), format: .jpeg, pixelSize: CGSize(width: 1000, height: 1000), displayFrame: testDisplay)
            return LocalFastPlannerPolicy.isEligible(request: BrainRequest(task: task, observation: Observation(frame: frame, app: testApp)), settings: settings)
        }
        for task in ["click publish next Friday at nine", "Please tap send on Monday.", "vajuta avalda järgmisel reedel kell üheksa", "try clicking publish next Friday at nine", "control click it next Friday"] {
            #expect(Grammar.clicksLater(task) && !isEligible(task), "\(task)")
        }
        for task in ["click the Friday tab", "vajuta homme nuppu", "publish it", "reply to Anna on Monday", "click"] {
            #expect(!Grammar.clicksLater(task), "\(task)")
        }
        #expect(isEligible("click the Friday tab"))
    }

    /// Asked on every partial: no more than a few looks at the words.
    @Test func costsNextToNothing() {
        let texts = Self.later.map { "click \($0)" } + ["click the Friday tab", "click Save", "press next week"]
        let clock = ContinuousClock()
        let best = (0..<20).map { _ in clock.measure { for text in texts { _ = Grammar.parse(text, apps: Self.apps) } } }.min() ?? .zero
        #expect(best / texts.count < .milliseconds(2), "\(best / texts.count) each, in a debug build")
    }
}
