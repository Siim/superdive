import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct ScrollAmountTests {
    static let apps = ["Safari", "Notes", "Pages", "Scroll Reverser"]

    @Test(arguments: [
        ("scroll down half a page", ScrollDirection.down, 0.5), ("scroll half a page up", .up, 0.5), ("scroll down two pages", .down, 2),
        ("scroll up by 3 pages", .up, 3), ("scroll down a page", .down, 1), ("scroll one page down", .down, 1), ("scroll two pages", .down, 2),
        ("scroll half a page", .down, 0.5), ("Superdive, scroll down a full page please", .down, 1), ("scroll down a lot", .down, 3),
        ("keri pool lehte alla", .down, 0.5), ("keri kaks lehekülge üles", .up, 2), ("keri alla pool ekraani", .down, 0.5), ("skrolli terve leht alla", .down, 1),
    ])
    func amounts(said: String, direction: ScrollDirection, pages: Double) {
        #expect(Grammar.parse(said, apps: Self.apps) == .scroll(direction, pages: pages))
        #expect(Grammar.isFastCommand(said))
    }

    /// Every wording from before goes exactly as far as it did.
    @Test(arguments: [
        ("scroll down", ScrollDirection.down), ("scroll up", .up), ("scroll down a bit", .down), ("scroll a bit up", .up), ("scroll down more", .down),
        ("scroll", .down), ("scroll to the top", .top), ("scroll all the way down", .bottom), ("go down", .down), ("keri alla", .down),
        ("keri natuke alla", .down), ("keri veidi üles", .up), ("keri lehte alla", .down), ("keri algusesse", .top),
        // New wordings of the same.
        ("scroll down a little bit", .down), ("scroll up slightly", .up), ("scroll down again", .down), ("keri natuke", .down), ("keri veel alla", .down),
        ("scroll back up", .up), ("keri tagasi üles", .up),
    ])
    func withoutAnAmount(said: String, direction: ScrollDirection) {
        #expect(Grammar.parse(said, apps: Self.apps) == .scroll(direction))
        #expect(Grammar.parse(said, apps: Self.apps)?.step == Step(kind: .scroll, direction: direction))
    }

    @Test(arguments: [
        "scroll to page 3", "scroll down to page 5", "scroll down 5", "scroll to the next page", "scroll down until you see the price", "scroll through my photos",
        "scroll the sidebar down", "scroll half", "scroll left", "page 2", "two pages", "print two pages", "delete a page", "half a page", "open Pages",
        "scroll down half a page and click Buy", "scroll down a bit in the sidebar", "keri kolmanda leheni", "keri paremale", "pool lehte", "leht alla",
        "write half a page about Tallinn", "again", "more", "a bit more", "back a bit", "veel", "natuke veel",
    ])
    func leavesOtherWordsAlone(said: String) {
        if case .scroll? = Grammar.parse(said, apps: Self.apps) { Issue.record("\(said) scrolls") }
    }

    @Test(arguments: [
        ("again", Command.scroll(.down, pages: 0.5)), ("once more", .scroll(.down, pages: 0.5)), ("veel", .scroll(.down, pages: 0.5)), ("uuesti", .scroll(.down, pages: 0.5)),
        ("a bit more", .scroll(.down, pages: 0.2)), ("a little more", .scroll(.down, pages: 0.2)), ("natuke veel", .scroll(.down, pages: 0.2)),
        ("back a bit", .scroll(.up, pages: 0.2)), ("go back up a little", .scroll(.up, pages: 0.2)), ("natuke tagasi", .scroll(.up, pages: 0.2)), ("too far", .scroll(.up, pages: 0.2)),
    ])
    func followsAScroll(said: String, wanted: Command) {
        #expect(ScrollAmount.again(Grammar.normalize(said), after: .scroll(.down, pages: 0.5)) == wanted)
        #expect(ScrollAmount.again(Grammar.normalize(said), after: .openApp("Notes")) == nil)
    }

    /// Which way "back" and "again" go, only the last scroll says. Nobody scrolls back to read on.
    @Test(arguments: [
        "scroll back a bit", "scroll back", "scroll back just a little", "scroll again", "scroll further", "scroll a bit more", "scroll another page", "scroll two more pages",
        "keri natuke tagasi", "keri tagasi natuke", "keri tagasi", "keri veel", "keri uuesti", "keri natuke veel", "keri veel natuke", "keri edasi", "skrolli tagasi",
    ])
    func withoutADirectionTheLastScrollDecides(said: String) {
        for (last, onward, back) in [(ScrollDirection.down, ScrollDirection.down, ScrollDirection.up), (.up, .up, .down)] {
            guard case .scroll(let direction, _)? = ScrollAmount.again(Grammar.normalize(said), after: .scroll(last, pages: 0.5)) else { Issue.record("\(said) isn't read"); return }
            #expect(direction == (said.contains("back") || said.contains("tagasi") ? back : onward), "\(said) after \(last)")
        }
    }

    /// Without a last scroll "back" may go either way, and "more" is down: people read on. That is instant too.
    @Test(arguments: [
        ("scroll again", nil), ("scroll further", nil), ("scroll more", nil), ("scroll a bit more", nil), ("scroll a little more", nil), ("scroll another page", 1.0), ("scroll two more pages", 2),
        ("Superdive, scroll a bit more please", nil),
        ("scroll once more", nil), ("scroll some more", nil), ("keri veel kord", nil), ("keri veel korra", nil),
        ("keri veel", nil), ("keri uuesti", nil), ("keri natuke veel", nil), ("keri veel natuke", nil), ("keri edasi", nil), ("keri veel üks leht", 1), ("skrolli edasi", nil), ("palun keri veel", nil),
    ] as [(String, Double?)])
    func moreIsDown(said: String, pages: Double?) {
        #expect(Grammar.parse(said, apps: Self.apps) == .scroll(.down, pages: pages))
        #expect(Grammar.isFastCommand(said))
    }

    @Test(arguments: ["scroll back a bit", "scroll back", "scroll back just a little", "keri natuke tagasi", "keri tagasi natuke", "keri tagasi", "skrolli tagasi"])
    func backAloneIsNotKnown(said: String) {
        #expect(Grammar.parse(said, apps: Self.apps) == nil)
    }

    @Test(arguments: [("scroll back a page", 1.0), ("scroll back two pages", 2), ("scroll back half a page", 0.5), ("scroll a page back", 1),
                      ("keri lehekülg tagasi", 1), ("keri kaks lehekülge tagasi", 2), ("keri tagasi pool lehte", 0.5), ("skrolli leht tagasi", 1)])
    func pagesBackAreUp(said: String, pages: Double) {
        #expect(Grammar.parse(said, apps: Self.apps) == .scroll(.up, pages: pages))
        #expect(ScrollAmount.again(Grammar.normalize(said), after: .scroll(.down)) == .scroll(.up, pages: pages))
        #expect(ScrollAmount.again(Grammar.normalize(said), after: .scroll(.up)) == .scroll(.down, pages: pages), "back to where it was")
    }

    @Test func theLastScrollSaysHowFar() {
        #expect(ScrollAmount.again("scroll again", after: .scroll(.up, pages: 2)) == .scroll(.up, pages: 2))
        #expect(ScrollAmount.again("scroll back", after: .scroll(.down, pages: 2)) == .scroll(.up, pages: 2))
        #expect(ScrollAmount.again("scroll back a bit", after: .scroll(.down, pages: 2)) == .scroll(.up, pages: 0.2))
        #expect(ScrollAmount.again("scroll two more pages", after: .scroll(.up)) == .scroll(.up, pages: 2))
        #expect(ScrollAmount.again("keri natuke veel", after: .scroll(.up)) == .scroll(.up, pages: 0.2))
        for said in ["scroll down", "scroll up a page", "scroll two pages", "scroll a bit", "keri alla", "scroll back to the top"] {
            #expect(ScrollAmount.again(said, after: .scroll(.up)) == nil, "\(said) says it itself")
        }
    }

    @Test func followsAnyScroll() {
        #expect(ScrollAmount.again("again", after: .scroll(.up)) == .scroll(.up), "the usual bit again")
        #expect(ScrollAmount.again("back a bit", after: .scroll(.bottom)) == .scroll(.up, pages: 0.2))
        #expect(ScrollAmount.again("back a bit", after: .scroll(.up)) == .scroll(.down, pages: 0.2))
        for said in ["keep going", "go back", "back", "do it", "again and again", "more coffee", "stop", "mine edasi"] {
            #expect(ScrollAmount.again(said, after: .scroll(.down)) == nil, "\(said)")
        }
    }

    @Test func aPageKeepsSomeContext() {
        #expect(ScrollAmount.points(pages: 1, height: 1000) == 850)
        #expect((400...450).contains(ScrollAmount.points(pages: 0.5, height: 1000)))
        #expect(ScrollAmount.points(pages: 500, height: 1000) == 8500, "never for minutes")
    }

    @Test func aStepCarriesTheAmount() throws {
        let step = Command.scroll(.down, pages: 0.5).step
        #expect(step.scrollPages == 0.5 && step.text == "0.5" && step.summary == "Scroll down half a page")
        #expect(Step(kind: .scroll, direction: .up).summary == "Scroll up")
        func valid(_ text: String?, _ direction: ScrollDirection? = .down) throws -> Step? {
            try Plan(steps: [Step(kind: .scroll, text: text, direction: direction)]).validated(maxSteps: 5).steps.first
        }
        #expect(try valid("2 pages")?.scrollPages == 2)
        #expect(try valid("a lot")?.text == nil && valid("-3")?.text == nil && valid("nan")?.text == nil, "an amount that isn't one is the usual bit")
        #expect(try valid("50")?.scrollPages == 10)
        #expect(try valid("2", .top)?.text == nil, "the top is where it is")
        #expect(try valid(nil, nil)?.direction == .down)
        #expect(BrainPrompt.system(for: .json).contains("how many pages"))
    }
}

@Suite struct PilotScrollAgainTests {
    @Test func againRepeatsAScrollAndNothingElse() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .done(obs) }, plans: [])
        rig.ax.windowFrame.set(CGRect(x: 100, y: 100, width: 800, height: 600))
        #expect(await rig.pilot.scrollAgain("again") == nil, "nothing scrolled yet")
        #expect(await rig.run("scroll down half a page") == .done(nil))
        #expect(await rig.run("again") == .done(nil))
        #expect(await rig.run("back a bit") == .done(nil))
        let scrolls = rig.hands.actions.get().compactMap { action -> String? in
            if case .scroll(let direction, _, let pages) = action { "\(direction) \(pages ?? 0)" } else { nil }
        }
        #expect(scrolls == ["down 0.5", "down 0.5", "up 0.2"])
        #expect(await rig.pilot.scrollAgain("again") == .scroll(.up, pages: 0.2))
        #expect(await rig.run("press escape") == .done(nil))
        #expect(await rig.pilot.scrollAgain("again") == nil, "something else came after it")
    }

    /// Twenty seconds of reading, or a scroll by hand, and there is no last scroll to go by: still at once, without a model.
    @Test(arguments: ["keri veel", "keri edasi", "scroll a bit more", "scroll further", "scroll again"])
    func moreIsInstantLongAfterTheLastScroll(said: String) async {
        for first in ["scroll down", nil] {
            let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .done(obs) }, plans: [])
            rig.ax.windowFrame.set(CGRect(x: 100, y: 100, width: 800, height: 600))
            if let first { #expect(await rig.run(first) == .done(nil)) }
            rig.advance(by: .seconds(20))
            #expect(await rig.run(said) == .done(nil))
            let directions = rig.hands.actions.get().compactMap { if case .scroll(let direction, _, _) = $0 { direction } else { nil } }
            #expect(directions == Array(repeating: .down, count: first == nil ? 1 : 2))
            #expect(rig.reflexes.routeCalls.get() == 0 && rig.brain.requests.get().isEmpty)
        }
    }

    /// The Grammar reads some of these too, and doesn't know which way the page went.
    @Test func backAndAgainGoByTheLastScroll() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .done(obs) }, plans: [])
        rig.ax.windowFrame.set(CGRect(x: 100, y: 100, width: 800, height: 600))
        for said in ["scroll down half a page", "scroll back a bit", "scroll up", "scroll again", "scroll more", "keri veel", "scroll back a page", "scroll down", "keri natuke tagasi"] {
            #expect(await rig.run(said) == .done(nil), "\(said)")
        }
        let scrolls = rig.hands.actions.get().compactMap { action -> String? in
            if case .scroll(let direction, _, let pages) = action { "\(direction) \(pages ?? 0)" } else { nil }
        }
        #expect(scrolls == ["down 0.5", "up 0.2", "up 0.0", "up 0.0", "up 0.0", "up 0.0", "down 1.0", "down 0.0", "up 0.2"])
    }

    @Test func againIsForgottenAfterAWhile() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .done(obs) }, plans: [])
        rig.ax.windowFrame.set(CGRect(x: 100, y: 100, width: 800, height: 600))
        #expect(await rig.run("scroll down") == .done(nil))
        #expect(await rig.pilot.scrollAgain("again") == .scroll(.down))
        rig.advance(by: ScrollAmount.againWindow)
        #expect(await rig.pilot.scrollAgain("again") == nil)
    }
}
