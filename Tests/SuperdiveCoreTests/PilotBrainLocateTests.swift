import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// Jev hands its doubts to the Brain: a Brain-planned target it can't find, several things matching one, or the opposite
/// control found re-plan at once on a sharp look, without using up `maxReplans`. The Brain may answer with `at`, a spot
/// the Pilot checks against Accessibility and the pixel-change grid before it acts.
@Suite struct PilotBrainLocateTests {
    /// The Pen tool's button, under the spot [0.30, 0.10] of the 1000 × 1000 test display.
    private static let pen = button(1, "Pen", CGRect(x: 290, y: 90, width: 20, height: 20))
    private static let penAt = Step(kind: .click, target: "the Pen tool", at: [0.30, 0.10])

    /// Jev doesn't see any target well enough to box it; every condition holds.
    private static func blind() -> ScriptedReflexes {
        ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5, visible: 0.1) : .done(obs) }
    }

    private static func scrolls(_ rig: PilotRig) -> Int {
        rig.hands.actions.get().filter { if case .scroll = $0 { true } else { false } }.count
    }

    private static func notes(_ rig: PilotRig) -> [String] {
        rig.events.get().compactMap { if case .note(let note) = $0 { note } else { nil } }
    }

    /// The detail of the frame the Brain was sent for its `index`th request.
    private static func detail(_ rig: PilotRig, request index: Int) -> FrameDetail? {
        let requests = rig.brain.requests.get()
        guard requests.indices.contains(index), let frame = requests[index].observation?.frame else { return nil }
        return rig.eyes.details.get()[frame.sequence]
    }

    // MARK: B2, B4: a miss goes back to the Brain first

    @Test func aBrainPlannedMissGoesBackToTheBrainWithoutScrolling() async {
        let rig = PilotRig(reflexes: Self.blind(), plans: [
            Plan(steps: [Step(kind: .click, target: "the Export button")]),
            Plan(reply: "It's in the File menu.", steps: []),
        ]) { $0.maxReplans = 0 }
        let outcome = await rig.run("export it, then close it")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().count == 2)
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find the Export button.")
        // On a sharp look: the Brain may point at it.
        #expect(Self.detail(rig, request: 1) == .look)
        // No re-plan used up: with none allowed, the task still goes on.
        #expect(outcome == .done("It's in the File menu."))
        #expect(!Self.notes(rig).contains { $0.hasPrefix("Scrolling to look for") })
    }

    @Test func aSecondMissOnTheSameTargetFallsBackToScrolling() async {
        let export = Step(kind: .click, target: "the Export button")
        let rig = PilotRig(reflexes: Self.blind(), plans: [Plan(steps: [export]), Plan(steps: [export])])
        /// How many Brain requests there were at each action.
        let requestsAtAction = Locked<[Int]>([])
        rig.hands.onPerform.set { [requests = rig.brain.requests] _ in
            requestsAtAction.mutate { $0.append(requests.get().count) }
        }
        _ = await rig.run("export it, then close it")
        #expect(rig.hands.actions.get() == [.scroll(.down, at: nil), .scroll(.down, at: nil)])
        // The first miss went to the Brain without scrolling; the second, on the same target, scrolled twice.
        #expect(requestsAtAction.get() == [2, 2])
        let reasons = rig.brain.requests.get().map(\.replanReason)
        #expect(reasons == [nil, "Couldn't find the Export button.", "Couldn't find the Export button."])
    }

    @Test func locateAsksAreCapped() async {
        let targets = ["the Export button", "the Share button", "the Print button", "the Archive button"]
        let rig = PilotRig(reflexes: Self.blind(),
                           plans: targets.map { Plan(steps: [Step(kind: .click, target: $0)]) }) { $0.maxReplans = 0 }
        let outcome = await rig.run("export it, then close it")
        // Three free asks; the fourth miss is scrolled for and then needs a re-plan, and none is left.
        #expect(rig.brain.requests.get().count == 4)
        #expect(Pilot.maxLocateAsks == 3)
        #expect(Self.scrolls(rig) == 2)
        #expect(outcome == .failed("Couldn't finish: Couldn't find the Archive button."))
    }

    @Test func aMenuBarTargetGoesBackToTheBrainButNeverScrolls() async {
        // The Brain is asked once for free; a second miss on it still never scrolls (scrolling can't reveal the
        // menu bar) and re-plans as before.
        let wifi = Step(kind: .click, target: "the Wi-Fi icon in the menu bar")
        let rig = PilotRig(reflexes: Self.blind(), plans: [Plan(steps: [wifi]), Plan(steps: [wifi])]) { $0.maxReplans = 1 }
        _ = await rig.run("turn the wifi off, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().map(\.replanReason)
            == [nil, "Couldn't find the Wi-Fi icon in the menu bar.", "Couldn't find the Wi-Fi icon in the menu bar."])
    }

    // MARK: B1: a spot the Brain pointed at

    @Test func aFreshBrainSpotClicksTheControlThere() async {
        let rig = PilotRig(reflexes: Self.blind(), plans: [Plan(steps: [Self.penAt])])
        rig.ax.elements.set([Self.pen])
        // A lookalike Pen would have Jev pick among them; the spot the Brain pointed at already says which.
        rig.ax.twins.set([button(2, "Pen", CGRect(x: 690, y: 90, width: 20, height: 20))])
        rig.reflexes.pickResult.set((1, 0.95))
        #expect(await rig.run("use the pen tool, then stop") == .done(nil))
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 300, y: 100), button: .left, count: 1)])
        #expect(rig.reflexes.pickCalls.get() == 0)
        #expect(Self.notes(rig).contains("Found Pen where the Brain pointed"))
        // Jev is still asked on the same look: its risk and done answers still count.
        #expect(rig.reflexes.asks.get().filter { $0.target != nil }.count == 1)
        // The spot's pixels were checked against the turn's look, ±8 pt around the 24 pt square.
        #expect(rig.eyes.changedRegions.get().first == CGRect(x: 280, y: 80, width: 40, height: 40))
    }

    @Test func aSpotOnACanvasIsClickedWhereTheBrainPointed() async {
        // Nothing Accessibility knows is there (a point on a canvas): the spot itself.
        let rig = PilotRig(reflexes: Self.blind(),
                           plans: [Plan(steps: [Step(kind: .click, target: "the white canvas", at: [0.42, 0.61])])])
        #expect(await rig.run("use the canvas, then stop") == .done(nil))
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 420, y: 610), button: .left, count: 1)])
        #expect(Self.notes(rig).contains("Using the spot the Brain pointed at for the white canvas"))
    }

    @Test func aStaleBrainSpotIsIgnored() async {
        // An earlier step changed the pixels where the Brain pointed: Jev grounds the step as usual.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.6, y: 0.6) : .done(obs)
        }, plans: [Plan(steps: [Self.penAt])])
        rig.ax.elements.set([Self.pen])
        rig.eyes.changedAnswers.set([true])
        _ = await rig.run("use the pen tool, then stop")
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 600, y: 600), button: .left, count: 1)])
        #expect(!Self.notes(rig).contains { $0.contains("where the Brain pointed") })
    }

    @Test func aBrainSpotOnAnotherDisplayIsIgnored() async {
        // The turn was planned on another display than the step looks at now: its spot means nothing here.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.6, y: 0.6) : .done(obs)
        }, plans: [Plan(steps: [Self.penAt])])
        // The Brain's look (the first frame) is of the display to the right.
        rig.eyes.display.set { $0 == 1 ? testDisplay.offsetBy(dx: 1000, dy: 0) : testDisplay }
        _ = await rig.run("use the pen tool, then stop")
        #expect(rig.brain.requests.get().first?.observation?.frame.sequence == 1)
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 600, y: 600), button: .left, count: 1)])
    }

    @Test func aBrainSpotOnTheOppositeControlReplans() async {
        let save = button(1, "Save", CGRect(x: 290, y: 90, width: 20, height: 20))
        let rig = PilotRig(reflexes: Self.blind(), plans: [
            Plan(steps: [Step(kind: .click, target: "the Don't Save button", risky: true, at: [0.30, 0.10])]),
            Plan(reply: "Left it open.", steps: []),
        ]) { $0.maxReplans = 0 }
        rig.ax.elements.set([save])
        let outcome = await rig.run("close it without saving, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Found Save, not the Don't Save button.")
        #expect(!Self.notes(rig).contains { $0.contains("where the Brain pointed") })
        // A locate ask: on a sharp look, and free.
        #expect(Self.detail(rig, request: 1) == .look)
        #expect(outcome == .done("Left it open."))
    }

    @Test func aBrainSpotOnAControlsEdgeClicksWhereItLands() async {
        // The spot hits Save's exposed edge; a click at Save's centre would land on the smaller Don't Save over it.
        let save = button(1, "Save", CGRect(x: 200, y: 500, width: 200, height: 40))
        let dontSave = button(2, "Don't Save", CGRect(x: 270, y: 505, width: 60, height: 30))
        let rig = PilotRig(reflexes: Self.blind(),
                           plans: [Plan(steps: [Step(kind: .click, target: "the Save button", at: [0.21, 0.52])])])
        rig.ax.elements.set([save, dontSave])
        _ = await rig.run("save it, then stop")
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 210, y: 520), button: .left, count: 1)])
    }

    @Test func aBrainSpotOnANeighbourReplans() async {
        // The spot comes from a downscaled look and may land one control off: a label that doesn't name the target is
        // never clicked on the spot's word alone. With nothing from Jev, the Brain hears what is at its spot, for free.
        let block = button(1, "Block Sender", CGRect(x: 290, y: 90, width: 20, height: 20))
        let rig = PilotRig(reflexes: Self.blind(), plans: [
            Plan(steps: [Step(kind: .click, target: "the Archive button", at: [0.30, 0.10])]),
            Plan(reply: "Left it.", steps: []),
        ]) { $0.maxReplans = 0 }
        rig.ax.elements.set([block])
        let outcome = await rig.run("archive it, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Found Block Sender, not the Archive button.")
        #expect(Self.detail(rig, request: 1) == .look)
        #expect(outcome == .done("Left it."))
        #expect(!Self.notes(rig).contains { $0.contains("where the Brain pointed") })
    }

    @Test func aBrainSpotOnANeighbourGivesWayToJevsBox() async {
        // Jev boxes the target elsewhere on the same look: that grounds the step, not the neighbour at the spot.
        let block = button(1, "Block Sender", CGRect(x: 290, y: 90, width: 20, height: 20))
        let archive = button(2, "Archive", CGRect(x: 590, y: 590, width: 20, height: 20))
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.6, y: 0.6, visible: 0.95, confidence: 0.95) : .done(obs)
        }, plans: [Plan(steps: [Step(kind: .click, target: "the Archive button", at: [0.30, 0.10])])])
        rig.ax.elements.set([block, archive])
        #expect(await rig.run("archive it, then stop") == .done(nil))
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 600, y: 600), button: .left, count: 1)])
    }

    @Test func aBrainSpotOnARiskyControlTooLargeToSnapToAsksFirst() async {
        // Nothing small enough to snap to: the click lands on what is there all the same, so its label is read for risk
        // and shown to the Guard.
        let deleteAll = button(1, "Delete All", CGRect(x: 300, y: 450, width: 400, height: 100))
        let rig = PilotRig(reflexes: Self.blind(),
                           plans: [Plan(steps: [Step(kind: .click, target: "the white canvas", at: [0.5, 0.5])])]) {
            $0.approval = .countdown(seconds: 3)
        }
        rig.ax.elements.set([deleteAll])
        _ = await rig.run("use the canvas, then stop")
        #expect(rig.guardian.modes.get().count == 1)
        #expect(rig.guardian.steps.get().first?.target == "Delete All")
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 500, y: 500), button: .left, count: 1)])
    }

    @Test func theLastBrainTurnScrollsForAMissInsteadOfAskingTheBrain() async {
        // No Brain turn is left to ask: the two blind scrolls still run, as before locate asks.
        let scrolled = Locked(false)
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs) }
            return scrolled.get() ? .found(obs, x: 0.5, y: 0.9) : .found(obs, x: 0.5, y: 0.5, visible: 0.1)
        }, plans: [Plan(steps: [Step(kind: .click, target: "the Privacy link")])]) { $0.maxTurns = 1 }
        rig.hands.onPerform.set { action in if case .scroll = action { scrolled.set(true) } }
        #expect(await rig.run("open the privacy page, then stop") == .done(nil))
        #expect(rig.hands.actions.get() == [.scroll(.down, at: nil), .click(at: CGPoint(x: 500, y: 900), button: .left, count: 1)])
        #expect(rig.brain.requests.get().count == 1)
    }

    @Test func aBrainSpotOverTerminalNeedsAnExplicitOK() async {
        let rig = PilotRig(reflexes: Self.blind(),
                           plans: [Plan(steps: [Step(kind: .click, target: "the prompt line", at: [0.42, 0.61])])]) {
            $0.approval = .countdown(seconds: 3)
        }
        rig.ax.windowOwnerAnswer.set { _ in "com.apple.Terminal" }
        _ = await rig.run("use the terminal, then stop")
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.ax.windowOwnerCalls.get().contains(CGPoint(x: 420, y: 610)))
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 420, y: 610), button: .left, count: 1)])
    }

    // MARK: B3: several matches

    @Test func severalMatchesGoBackOnASharpLookForFree() async {
        let target = "the Delete button"
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs) }
            var verdict = Verdict.found(obs, x: 0.5, y: 0.5, confidence: 0.5)
            verdict.targetCount = .several
            return verdict
        }, plans: [Plan(steps: [Step(kind: .click, target: target)]), Plan(reply: "Which one?", steps: [])]) {
            $0.maxReplans = 0
        }
        let outcome = await rig.run("delete it, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Several things match \(target). Describe it more specifically.")
        #expect(Self.detail(rig, request: 1) == .look)
        #expect(outcome == .done("Which one?"))
    }

    @Test func aScrollThatScrollsAnywayGetsNoFreeRePlan() async {
        // A scroll whose place matches several things scrolls the front window instead (the safety lane's
        // `targetedScroll`): no locate re-plan is owed, so a done condition it then misses uses up a re-plan as usual.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs, 0.1) }
            var verdict = Verdict.found(obs, x: 0.5, y: 0.5, confidence: 0.5)
            verdict.targetCount = .several
            return verdict
        }, plans: [Plan(steps: [Step(kind: .scroll, target: "the sidebar", direction: .down,
                                     doneWhen: "the Archive folder shows")]),
                   Plan(reply: "Scrolled.", steps: [])]) { $0.maxReplans = 0 }
        let outcome = await rig.run("find the archive folder, then stop")
        #expect(rig.hands.actions.get() == [.scroll(.down, at: nil)])
        #expect(rig.brain.requests.get().count == 1)
        #expect(outcome == .failed("Couldn't finish: Did \"Scroll down\", but \"the Archive folder shows\" didn't happen (outcome unknown)."))
    }

    // MARK: B5: a still screen isn't loading

    /// Jev calls the screen loading on every look, with the target boxed at (500, 500).
    private static func loadingReflexes() -> ScriptedReflexes {
        ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs) }
            var verdict = Verdict.found(obs, x: 0.5, y: 0.5)
            verdict.screen = .loading
            verdict.screenProbabilities = [.loading: 0.85, .ready: 0.1, .dialog: 0.03, .error: 0.02]
            return verdict
        }
    }

    @Test func aStillScreenJevCallsLoadingDoesntWaitOutTheCap() async {
        #expect(PilotSettings().stillLoadingGrace == .milliseconds(1500))
        let canvas = Step(kind: .click, target: "the white canvas")
        let still = PilotRig(reflexes: Self.loadingReflexes(), plans: [Plan(steps: [canvas])]) {
            $0.loadingCap = Starved.patience
            $0.stillLoadingGrace = .milliseconds(30)
        }
        let started = ContinuousClock.now
        #expect(await still.run("use the canvas, then stop") == .done(nil))
        #expect(started.duration(to: .now) < Starved.patience - Starved.lag)
        #expect(still.hands.actions.get() == [.click(at: CGPoint(x: 500, y: 500), button: .left, count: 1)])
        #expect(Self.notes(still).filter { $0 == Pilot.stillScreenNote } == ["The screen is still, so it isn't loading"])
        // The whole screen is watched, from the first frame Jev called loading.
        #expect(still.eyes.changedRegions.get().first == .some(nil))

        // A spinner or a page still drawing changes pixels: it keeps waiting, up to the cap.
        let moving = PilotRig(reflexes: Self.loadingReflexes(), plans: [Plan(steps: [canvas])]) {
            $0.loadingCap = .milliseconds(200)
            $0.stillLoadingGrace = .milliseconds(30)
        }
        moving.eyes.changedAnswers.set(Array(repeating: true, count: 200))
        _ = await moving.run("use the canvas, then stop")
        #expect(moving.hands.actions.get().isEmpty)
        #expect(moving.brain.requests.get().last?.replanReason == "TestApp kept loading.")
        #expect(!Self.notes(moving).contains(Pilot.stillScreenNote))
    }
}
