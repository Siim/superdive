import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

private let signal = HiddenApp(bundleID: "org.whispersystems.signal-desktop", name: "Signal")
private let signalApp = AppInfo(name: "Signal", bundleID: signal.bundleID, pid: 7)
private let notesApp = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 9)
/// Stands for everything a hidden app shows. It must never be in anything a model gets.
private let codeWord = "ZEBRA"

private final class HiddenGuard: ActionGuard, @unchecked Sendable {
    let allows: Locked<Bool>
    let asked = Locked<[HiddenAppInTheWay]>([])
    let confirmed = Locked<[Step]>([])
    init(allows: Bool) { self.allows = Locked(allows) }

    func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
        confirmed.mutate { $0.append(step) }
        return true
    }

    func allowHidden(_ step: Step, _ hidden: HiddenAppInTheWay) async -> Bool {
        asked.mutate { $0.append(hidden) }
        return allows.get()
    }
}

/// Hands that refuse as `CGEventHands` does while `covered` is hidden: clicks and keys land in it, and it can't be opened.
private final class CoveredHands: Hands, @unchecked Sendable {
    let hidden: HiddenApps
    let covered = Locked<HiddenApp?>(nil)
    let actions = Locked<[Action]>([])
    let onPerform = Locked<@Sendable (Action) -> Void>({ _ in })
    init(_ hidden: HiddenApps) { self.hidden = hidden }

    func perform(_ action: Action) async throws {
        if case .openApp(let name) = action {
            if let app = hidden.hiddenNow.first(where: { $0.name == name || name == AppInfo.hiddenAppName }) {
                throw HiddenAppInTheWay(app: app, wanted: true)
            }
        } else if case .move = action {
        } else if let app = covered.get(), hidden.hides(app.bundleID) {
            throw HiddenAppInTheWay(app: app)
        }
        actions.mutate { $0.append(action) }
        onPerform.get()(action)
    }
}

private struct HiddenRig {
    let hidden: HiddenApps
    let eyes = FakeEyes()
    let ax = FakeAccessibility()
    let reflexes: ScriptedReflexes
    let brain: ScriptedBrain
    let hands: CoveredHands
    let guardian: HiddenGuard
    let recipes = RecipeStore(fileURL: nil)
    let pilot: Pilot

    init(plans: [Plan] = [], allows: Bool = true, hidden: [HiddenApp] = [signal], apps: [String] = ["Notes", "Gmail"],
         reflexes: ScriptedReflexes = readyReflexes(), configure: (inout PilotSettings) -> Void = { _ in }) {
        let list = HiddenApps(hidden)
        self.hidden = list
        self.reflexes = reflexes
        brain = ScriptedBrain(plans)
        hands = CoveredHands(list)
        guardian = HiddenGuard(allows: allows)
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        settings.verifyTimeout = .milliseconds(60)
        settings.loadingCap = .milliseconds(80)
        settings.waitTimeout = .milliseconds(80)
        configure(&settings)
        pilot = Pilot(ports: PilotPorts(eyes: eyes, accessibility: ax, reflexes: reflexes, brain: brain, hands: hands,
                                        guardian: guardian, apps: FakeApps(names: apps), recipes: recipes, hiddenApps: list),
                      settings: settings)
    }

    /// Everything the Brain was sent, as text: the requests in full, and the prompts made of them.
    var sent: String {
        var text = ""
        for request in brain.requests.get() { dump(request, to: &text) }
        return text
    }

    func bringToFront(_ app: AppInfo) {
        ax.front.set(app)
        eyes.app.set(app)
    }
}

/// Hidden apps in a task: nothing of theirs reaches a model, and a task that needs one asks.
@Suite struct PilotHiddenAppsTests {
    /// The readers leave a hidden app out themselves. Should one of them slip (it came to the front between two reads, or a
    /// new reader forgot), the Pilot still doesn't pass it on.
    @Test func whatAHiddenAppShowsNeverReachesAModel() async {
        let rig = HiddenRig(plans: [Plan(reply: "Nothing to do.", steps: [])])
        rig.bringToFront(signalApp)
        rig.ax.windowTitle.set("\(codeWord) family chat")
        rig.ax.selected.set("\(codeWord) selected")
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextArea", label: "\(codeWord) draft",
                                     frame: CGRect(x: 100, y: 800, width: 400, height: 40), ownerBundleID: signal.bundleID))
        rig.ax.pointer.set(CGPoint(x: 120, y: 120))
        rig.ax.hovered.set(UIElement(id: 2, role: "AXButton", label: "\(codeWord) call",
                                     frame: CGRect(x: 100, y: 100, width: 40, height: 40), ownerBundleID: signal.bundleID))
        rig.ax.elements.set([UIElement(id: 3, role: "AXButton", label: "\(codeWord) row",
                                       frame: CGRect(x: 0, y: 0, width: 40, height: 40),
                                       ownerBundleID: signal.bundleID + ".helper")])
        _ = await rig.pilot.run("say what is here and then say it again")

        let request = rig.brain.requests.get().first
        #expect(request != nil)
        #expect(!rig.sent.contains(codeWord), "\(rig.sent)")
        #expect(!rig.sent.localizedCaseInsensitiveContains("signal"), "\(rig.sent)")
        #expect(request?.observation?.app?.isHiddenApp == true)
        let sections = BrainPrompt.screenSections(request?.observation, missing: "none").joined(separator: "\n")
        #expect(sections.contains("The user hides the app in front from you."))
        #expect(!sections.localizedCaseInsensitiveContains("signal"))
        #expect(rig.reflexes.asks.get().allSatisfy { !String(describing: $0).contains(codeWord) })
    }

    /// A coding agent can't ask for a hidden app: it is refused with no card, and isn't told which app it is.
    @Test func aCodingAgentIsRefusedAndNotToldWhichAppIsHidden() async {
        // In front as its task starts.
        let front = HiddenRig(plans: [Plan(reply: "I read it", steps: [])])
        front.bringToFront(.hiddenApp(pid: signalApp.pid))
        // Its window is over what the task would click.
        let covered = HiddenRig(plans: [Plan(steps: [Step(kind: .click, target: "the Save button")])])
        covered.bringToFront(notesApp)
        covered.hands.covered.set(signal)
        // It comes to the front in the middle of the task.
        let later = HiddenRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+tab")], more: true), Plan(reply: "I read it", steps: [])])
        later.bringToFront(notesApp)
        later.hands.onPerform.set { [ax = later.ax, eyes = later.eyes] _ in
            ax.front.set(.hiddenApp(pid: signalApp.pid))
            eyes.app.set(.hiddenApp(pid: signalApp.pid))
        }
        for (rig, plans, place) in [(front, 0, "in front"), (covered, 1, "over the target"), (later, 1, "came to the front")] {
            guard case .failed(let reason) = await rig.pilot.run("press save and then read what is there", origin: .agent) else {
                Issue.record("not refused: \(place)")
                continue
            }
            #expect(reason.contains("hides an app from Superdive") && !reason.contains("Signal"), "\(place): \(reason)")
            #expect(rig.guardian.asked.get().isEmpty, "\(place)")
            #expect(rig.brain.requests.get().count == plans, "\(place)")
            #expect(!rig.sent.contains("Signal"), "\(place)")
        }
        #expect(covered.hands.actions.get().isEmpty)
    }

    /// One that floats over the screen is in no picture, so while nothing needs it a coding agent's task goes on.
    @Test func aHiddenAppsFloatingPanelDoesNotEndACodingAgentsTask() async {
        let rig = HiddenRig(plans: [Plan(reply: "I read it", steps: [])])
        rig.bringToFront(notesApp)
        rig.ax.onTop.set([signal.bundleID])
        #expect(await rig.pilot.run("press save and then read what is there", origin: .agent) == .done("I read it"))
        #expect(!rig.sent.contains("Signal"))
    }

    @Test func anOrdinaryAppInFrontSaysNothingOfHiddenOnes() async {
        let rig = HiddenRig(plans: [Plan(reply: "Nothing to do.", steps: [])])
        rig.bringToFront(notesApp)
        rig.ax.windowTitle.set("Groceries")
        _ = await rig.pilot.run("say what is here and then say it again")
        let request = rig.brain.requests.get().first
        #expect(request?.observation?.window == "Groceries")
        #expect(request?.observation?.app == notesApp)
        let sections = BrainPrompt.screenSections(request?.observation, missing: "none").joined()
        #expect(!sections.contains("hides the app"))
        #expect(!rig.sent.contains("Signal"))
    }

    @Test func openingAHiddenAppAsksFirstAndOnlyForThisTask() async {
        let rig = HiddenRig()
        rig.hands.onPerform.set { [ax = rig.ax] action in
            if case .openApp = action { ax.front.set(signalApp) }
        }
        #expect(await rig.pilot.run("open Signal") == .done(nil))
        #expect(rig.guardian.asked.get() == [HiddenAppInTheWay(app: signal, wanted: true)])
        #expect(rig.hands.actions.get() == [.openApp("Signal")])
        #expect(rig.reflexes.routeCalls.get() == 0)
        #expect(rig.brain.requests.get().isEmpty)
        // Hidden again as soon as the task is over, and the next one asks again.
        #expect(rig.hidden.hides(signal.bundleID))
        rig.ax.front.set(notesApp)
        _ = await rig.pilot.run("open Signal")
        #expect(rig.guardian.asked.get().count == 2)
    }

    @Test func saidNoToTheAppStaysHiddenAndTheTaskEnds() async {
        let rig = HiddenRig(allows: false)
        #expect(await rig.pilot.run("open Signal") == .failed("Signal stays hidden from Superdive."))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.guardian.asked.get().count == 1)
        #expect(rig.hidden.hides(signal.bundleID))
    }

    @Test func neverAskStillAsksAboutAHiddenApp() async {
        let rig = HiddenRig(allows: false) { $0.approval = .automatic }
        #expect(await rig.pilot.run("open Signal") == .failed("Signal stays hidden from Superdive."))
        #expect(rig.guardian.asked.get().count == 1)
    }

    /// The names are matched among all the apps: hiding Mail doesn't get in the way of Gmail.
    @Test func anAppWithASimilarNameIsNotTheHiddenOne() async {
        let rig = HiddenRig(hidden: [HiddenApp(bundleID: "com.apple.mail", name: "Mail")])
        rig.hands.onPerform.set { [ax = rig.ax] action in
            if case .openApp = action { ax.front.set(AppInfo(name: "Gmail", bundleID: "com.example.gmail", pid: 12)) }
        }
        #expect(await rig.pilot.run("open Gmail") == .done(nil))
        #expect(rig.guardian.asked.get().isEmpty)
        #expect(rig.hands.actions.get() == [.openApp("Gmail")])
    }

    static let boldRequest = "select everything and then bold it"
    static let boldPlan = Plan(steps: [keyStep("cmd+a"), keyStep("cmd+b")])

    @Test func aHiddenAppInTheWayIsAskedAboutAndTheStepThenRuns() async {
        let rig = HiddenRig(plans: [Self.boldPlan])
        rig.hands.covered.set(signal)
        #expect(await rig.pilot.run(Self.boldRequest) == .done(nil))
        #expect(rig.guardian.asked.get() == [HiddenAppInTheWay(app: signal)])
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+b")])
        #expect(rig.hidden.hides(signal.bundleID))
        // What the task may have seen there stays out of the next ones, and its steps aren't kept.
        #expect(await rig.recipes.count() == 0)
        let recap = await rig.pilot.recentTasks(now: .now).last
        #expect(recap?.app == nil)
        #expect(recap?.steps.isEmpty == true)
    }

    @Test func saidNoToAnAppInTheWayTheBrainFindsAnotherWayOnceWithoutHearingItsName() async {
        let rig = HiddenRig(plans: [Self.boldPlan, Self.boldPlan], allows: false)
        rig.hands.covered.set(signal)
        #expect(await rig.pilot.run(Self.boldRequest)
            == .failed("Signal is in the way, and it stays hidden from Superdive."))
        #expect(rig.guardian.asked.get().count == 1, "one no is enough")
        #expect(rig.brain.requests.get().count == 2)
        #expect(rig.brain.requests.get().last?.replanReason?.contains("Something the user hides from you covers") == true)
        #expect(!rig.sent.localizedCaseInsensitiveContains("signal"))
        #expect(rig.hands.actions.get().isEmpty)
        // Nor does a later task's Brain hear it from how this one ended.
        _ = await rig.pilot.run("say what is here and then say it again")
        #expect(!rig.sent.localizedCaseInsensitiveContains("signal"))
    }

    /// Whose window a click would land on is known before anything is asked: "Send in Signal?" would be the wrong question.
    @Test func aClickThatWouldLandInAHiddenAppAsksForTheAppFirst() async {
        let rig = HiddenRig(plans: [Plan(steps: [Step(kind: .click, target: "the Send button", risky: true)])], allows: false)
        rig.ax.windowOwnerAnswer.set { _ in signal.bundleID }
        _ = await rig.pilot.run("press the thing and then stop")
        #expect(rig.guardian.asked.get().first == HiddenAppInTheWay(app: signal))
        #expect(rig.guardian.confirmed.get().isEmpty)
        #expect(rig.hands.actions.get().allSatisfy { if case .move = $0 { true } else { false } })
    }

    /// "Reply to this" with a hidden app in front: the Brain can only call it "the hidden app", and gets it if the user agrees.
    @Test func theBrainAsksForTheAppInFrontWithoutKnowingWhichItIs() async {
        let rig = HiddenRig(plans: [Plan(steps: [Step(kind: .openApp, app: AppInfo.hiddenAppName)]),
                                    Plan(steps: [keyStep("cmd+a")])])
        rig.bringToFront(signalApp)
        rig.ax.windowTitle.set("\(codeWord) family chat")
        #expect(await rig.pilot.run("select everything here and then stop") == .done(nil))
        #expect(rig.guardian.asked.get() == [HiddenAppInTheWay(app: signal, wanted: true)])
        let requests = rig.brain.requests.get()
        #expect(requests.count == 2)
        #expect(requests.first?.observation?.window == nil)
        #expect(requests.last?.observation?.app == signalApp)
        #expect(requests.last?.observation?.window == "\(codeWord) family chat")
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
    }

    /// A correction carries the same task on; it isn't asked about the same app again. Another task is.
    @Test func aCorrectionKeepsWhatItsTaskWasAllowed() async {
        let rig = HiddenRig(plans: [Self.boldPlan, Self.boldPlan, Self.boldPlan])
        rig.hands.covered.set(signal)
        _ = await rig.pilot.run(Self.boldRequest, task: 1)
        _ = await rig.pilot.run(Self.boldRequest, task: 1)
        #expect(rig.guardian.asked.get().count == 1)
        #expect(rig.hidden.hides(signal.bundleID))
        _ = await rig.pilot.run(Self.boldRequest, task: 2)
        #expect(rig.guardian.asked.get().count == 2)
    }

    /// Hidden in the middle of a task, it is gone from the next look on.
    @Test func hidingAnAppWorksInARunningTask() async {
        let rig = HiddenRig(plans: [Self.boldPlan, Plan(reply: "Done.", steps: [])], allows: false, hidden: [])
        rig.bringToFront(signalApp)
        rig.hands.covered.set(signal)
        rig.hands.onPerform.set { [hidden = rig.hidden] _ in hidden.set([signal]) }
        _ = await rig.pilot.run(Self.boldRequest)
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
        #expect(rig.guardian.asked.get().count == 1)
        #expect(rig.brain.requests.get().last?.observation?.app?.isHiddenApp == true)
    }

    @Test func aRouterNeverGetsAHiddenAppsName() async {
        let reflexes = readyReflexes()
        let routed = Locked<[String]>([])
        reflexes.routeHandler.set { _, apps in
            routed.set(apps)
            throw SuperdiveError.missingKey("Jev")
        }
        let rig = HiddenRig(plans: [Plan(reply: "ok", steps: [])], reflexes: reflexes)
        rig.bringToFront(notesApp)
        _ = await rig.pilot.run("make it nicer")
        #expect(!routed.get().contains("Signal"))
        #expect(!rig.sent.contains("Signal"))
    }

    @Test func aGuardThatDoesNotKnowTheQuestionSaysNo() async {
        #expect(await FakeGuard().allowHidden(Step(kind: .wait), HiddenAppInTheWay(app: signal)) == false)
    }
}
