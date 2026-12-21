import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct RecipeTests {
    // MARK: Reading requests

    @Test func requestsReadTheSameHoweverTheyArePaddedOrPunctuated() {
        let plain = Recipe.key(for: "open Mail and archive the top email")
        #expect(plain == "open mail and archive the top email")
        #expect(Recipe.key(for: "Hey Superdive, please open Mail and archive the top email.") == plain)
        #expect(Recipe.key(for: "Can you open Mail and archive the top email, thanks?") == plain)
        #expect(Recipe.key(for: "palun ava Mail") == "ava mail")
        #expect(Recipe.key(for: "open Mail and archive the second email") != plain)
    }

    @Test func questionsAndLookupsAskForAnAnswer() {
        #expect(Recipe.asksForAnAnswer("what's my next meeting"))
        #expect(Recipe.asksForAnAnswer("Can you check if it was sent?"))
        #expect(Recipe.asksForAnAnswer("summarize this page"))
        #expect(Recipe.asksForAnAnswer("mis kell on"))
        #expect(!Recipe.asksForAnAnswer("Can you open Mail and archive the top email?"))
        #expect(!Recipe.asksForAnAnswer("select everything and then bold it"))
    }

    // MARK: Which steps a recipe keeps

    @Test func typedTextIsKeptOnlyWhenItIsTheUsersOwnWords() {
        let request = "Write hello world in a new note"
        #expect(Recipe.replayable(Step(kind: .type, text: "Hello world."), request: request)?.text == "Hello world.")
        #expect(Recipe.replayable(Step(kind: .type, text: "The page is about cats."), request: request) == nil)
        #expect(Recipe.replayable(Step(kind: .type, text: "hello"), request: "say hellooo") == nil)
    }

    @Test func placesOnAnOldScreenAndShowOnlyStepsAreDropped() {
        let click = Step(kind: .click, target: "the Archive button", at: [0.4, 0.1], display: 2)
        let kept = Recipe.replayable(click, request: "archive it")
        #expect(kept?.target == "the Archive button")
        #expect(kept?.at == nil)
        #expect(kept?.display == nil)
        #expect(Recipe.replayable(Step(kind: .say, text: "Done"), request: "x") == nil)
        #expect(Recipe.replayable(Step(kind: .point, target: "x"), request: "x") == nil)
        #expect(Recipe.replayable(Step(kind: .drag, target: "x", path: [[0, 0], [1, 1]]), request: "x") == nil)

        let guarded = Step(kind: .click, target: "Save", unless: [
            Contingency(when: "a dialog asks to keep changes", steps: [Step(kind: .click, target: "Keep")]),
            Contingency(when: "a summary shows", steps: [Step(kind: .say, text: "It says hi")]),
        ])
        #expect(Recipe.replayable(guarded, request: "save it")?.unless.map(\.when) == ["a dialog asks to keep changes"])
    }

    // MARK: Storage

    @Test func recipesSurviveARestartInAFileOnlyTheUserCanRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("recipes.json")
        let recipe = Recipe(key: "open mail", app: "com.apple.mail", steps: [Step(kind: .openApp, app: "Mail")])

        let store = RecipeStore(fileURL: url)
        await store.save(recipe)
        await store.flush()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let reopened = RecipeStore(fileURL: url)
        await reopened.preload()
        #expect(await reopened.recipe(key: "open mail", app: "com.apple.mail")?.steps == recipe.steps)
        #expect(await reopened.recipe(key: "open mail", app: "com.apple.Notes") == nil)
        await reopened.noteUse(key: "open mail", app: "com.apple.mail")
        await reopened.flush()
        #expect(await RecipeStore(fileURL: url).recipe(key: "open mail", app: "com.apple.mail")?.uses == 1)

        await reopened.removeAll()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func wildcardAppRecipesMatchFromAnyFrontmostAppAndExactAppTakesPriority() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("recipes.json")

        let wildcard = Recipe(key: "open notes and start a new note", app: Recipe.anyApp,
                              steps: [Step(kind: .openApp, app: "Notes"), keyStep("cmd+n")])
        let specific = Recipe(key: "open notes and start a new note", app: "com.apple.Safari",
                              steps: [Step(kind: .openApp, app: "Notes"), keyStep("cmd+shift+n")])

        let store = RecipeStore(fileURL: url)
        await store.save(wildcard)
        #expect(await store.recipe(key: wildcard.key, app: "com.apple.Finder")?.steps == wildcard.steps)
        #expect(await store.recipe(key: wildcard.key, app: "com.apple.Safari")?.steps == wildcard.steps)
        #expect(await store.recipe(key: wildcard.key, app: Recipe.anyApp)?.steps == wildcard.steps)

        // App-specific entry takes precedence over wildcard when present.
        await store.save(specific)
        #expect(await store.recipe(key: wildcard.key, app: "com.apple.Safari")?.steps == specific.steps)
        #expect(await store.recipe(key: wildcard.key, app: "com.apple.Finder")?.steps == wildcard.steps)

        // Uses increment on wildcard when looked up via a concrete app.
        await store.noteUse(key: wildcard.key, app: "com.apple.Finder")
        await store.flush()
        let reopened = RecipeStore(fileURL: url)
        #expect(await reopened.recipe(key: wildcard.key, app: "com.apple.mail")?.uses == 1)
    }

    @Test func theLeastRecentlyUsedRecipesGoPastCapacity() async {
        let store = RecipeStore(fileURL: nil)
        let start = Date(timeIntervalSince1970: 1_000_000)
        for index in 0...RecipeStore.capacity {
            await store.save(Recipe(key: "task \(index)", app: "app", steps: [Step(kind: .key, keys: "cmd+a")],
                                    savedAt: start.addingTimeInterval(Double(index))))
        }
        #expect(await store.count() == RecipeStore.capacity)
        #expect(await store.recipe(key: "task 0", app: "app") == nil)
        #expect(await store.recipe(key: "task \(RecipeStore.capacity)", app: "app") != nil)
    }
}

// MARK: - Recipes in the Pilot

/// Compound requests skip the Grammar and the Router, so the Brain plans them.
private let boldRequest = "select everything and then bold it"
private let boldPlan = Plan(steps: [keyStep("cmd+a"), keyStep("cmd+b")])

private struct RecipeRig {
    let brain: ScriptedBrain
    let recipes = RecipeStore(fileURL: nil)
    let hands = RecordingHands()
    let ax = FakeAccessibility()
    let guardian = FakeGuard()
    let pilot: Pilot

    init(plans: [Plan], reflexes: ScriptedReflexes = readyReflexes(),
         configure: (inout PilotSettings) -> Void = { _ in }) {
        brain = ScriptedBrain(plans)
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        settings.verifyTimeout = .milliseconds(60)
        settings.loadingCap = .milliseconds(80)
        settings.waitTimeout = .milliseconds(80)
        configure(&settings)
        pilot = Pilot(ports: PilotPorts(eyes: FakeEyes(), accessibility: ax, reflexes: reflexes, brain: brain,
                                        hands: hands, guardian: guardian, apps: FakeApps(), recipes: recipes),
                      settings: settings)
    }

    var brainTurns: Int { brain.requests.get().count }

    func seed(_ request: String, _ steps: [Step]) async {
        await recipes.save(Recipe(key: Recipe.key(for: request), app: Recipe.appKey(for: testApp)!, steps: steps))
    }

    func recipe(_ request: String) async -> Recipe? {
        await recipes.recipe(key: Recipe.key(for: request), app: Recipe.appKey(for: testApp)!)
    }
}

@Suite struct PilotRecipeTests {
    @Test func aRepeatedTaskRunsTheStepsThatWorkedWithoutTheBrain() async {
        let rig = RecipeRig(plans: [boldPlan, boldPlan])

        #expect(await rig.pilot.run(boldRequest) == .done(nil))
        #expect(rig.brainTurns == 1)
        #expect(await rig.recipe(boldRequest)?.steps == boldPlan.steps)

        #expect(await rig.pilot.run("Please select everything and then bold it.") == .done(nil))
        #expect(rig.brainTurns == 1)
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+b"), pressed("cmd+a"), pressed("cmd+b")])
        #expect(await rig.recipe(boldRequest)?.uses == 1)
    }

    /// Asked again right after a replay, the replay didn't do what the user wanted: the Brain plans it afresh.
    @Test func askedAgainRightAfterAReplayTheBrainPlansItAfresh() async {
        let rig = RecipeRig(plans: [boldPlan, boldPlan])
        _ = await rig.pilot.run(boldRequest)
        _ = await rig.pilot.run(boldRequest)
        #expect(rig.brainTurns == 1)

        #expect(await rig.pilot.run(boldRequest) == .done(nil))
        #expect(rig.brainTurns == 2)
        #expect(await rig.recipe(boldRequest)?.uses == 0)
    }

    @Test func aRecipeRunsOnlyFromTheAppItWasAskedIn() async {
        let rig = RecipeRig(plans: [boldPlan, boldPlan])
        _ = await rig.pilot.run(boldRequest)
        rig.ax.front.set(AppInfo(name: "Pages", bundleID: "com.apple.iWork.Pages", pid: 77))

        #expect(await rig.pilot.run(boldRequest) == .done(nil))
        #expect(rig.brainTurns == 2)
    }

    @Test func questionsAndTextTheBrainWroteAreNeverKept() async {
        let rig = RecipeRig(plans: [
            Plan(steps: [keyStep("cmd+c")]),
            Plan(steps: [Step(kind: .type, text: "The page is about cats."), keyStep("cmd+s")]),
        ])
        #expect(await rig.pilot.run("what is selected and then copy it") == .done(nil))
        _ = await rig.pilot.run("write a summary of this page and then save it")
        #expect(await rig.recipes.count() == 0)
    }

    /// A step the screen no longer has hands the task to the Brain; what finished it becomes the recipe.
    @Test func aReplayTheBrainHadToFinishKeepsWhatFinishedIt() async {
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.target == "the Gone button" { return .screen(obs, .ready) }
            return ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        }
        let rig = RecipeRig(plans: [Plan(steps: [keyStep("cmd+b")])], reflexes: reflexes)
        await rig.seed(boldRequest, [keyStep("cmd+a"), Step(kind: .click, target: "the Gone button")])

        #expect(await rig.pilot.run(boldRequest) == .done(nil))
        #expect(rig.brainTurns >= 1)
        #expect(await rig.recipe(boldRequest)?.steps == [keyStep("cmd+a"), keyStep("cmd+b")])
    }

    @Test func aReplayTheUserDeclinedIsForgotten() async {
        let rig = RecipeRig(plans: [])
        await rig.seed(boldRequest, [Step(kind: .key, keys: "cmd+return", risky: true)])
        rig.guardian.answer.set(false)

        if case .stopped = await rig.pilot.run(boldRequest) {} else { Issue.record("expected the declined replay to stop") }
        #expect(rig.brainTurns == 0)
        #expect(await rig.recipe(boldRequest) == nil)
    }

    /// With automatic approval a replayed send or delete wouldn't be asked about, so a task that fired one is never kept.
    @Test func aTaskThatSentOrDeletedSomethingIsNotKept() async {
        let rig = RecipeRig(plans: [Plan(steps: [keyStep("cmd+a"), Step(kind: .key, keys: "cmd+return", risky: true)])])
        #expect(await rig.pilot.run(boldRequest) == .done(nil))
        #expect(rig.hands.actions.get().contains(pressed("cmd+return")))
        #expect(await rig.recipes.count() == 0)
        #expect(Recipe.replayable(Step(kind: .click, target: "Send", risky: true), request: "send it") == nil)
    }

    /// A re-plan after a step failed may redo steps already done; the recipe would do them twice.
    @Test func aTaskThatHadToReplanIsNotKept() async {
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.doneWhen == "the text is bold" { return .screen(obs, .ready, done: 0.02) }
            return ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        }
        let rig = RecipeRig(plans: [
            Plan(steps: [keyStep("cmd+a"), keyStep("cmd+b", doneWhen: "the text is bold")]),
            Plan(steps: [keyStep("cmd+a"), keyStep("cmd+i")]),
        ], reflexes: reflexes)
        _ = await rig.pilot.run(boldRequest)
        #expect(rig.brainTurns == 2)
        #expect(await rig.recipes.count() == 0)
    }

    @Test func withReuseOffNothingIsKeptOrReused() async {
        let rig = RecipeRig(plans: [boldPlan, boldPlan]) { $0.reuseSteps = false }
        _ = await rig.pilot.run(boldRequest)
        _ = await rig.pilot.run(boldRequest)
        #expect(rig.brainTurns == 2)
        #expect(await rig.recipes.count() == 0)
    }

    @Test func openAppFirstRecipeIsStoredUnderWildcardAndReplaysFromAnyApp() async {
        let openNotesPlan = Plan(steps: [Step(kind: .openApp, app: "Notes"), keyStep("cmd+n")])
        let rig = RecipeRig(plans: [openNotesPlan, openNotesPlan])
        let notesApp = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 21)
        let safariApp = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 22)
        rig.hands.onPerform.set { [front = rig.ax.front] action in
            if case .openApp("Notes") = action { front.set(notesApp) }
        }

        let request = "open Notes and start a new note"
        #expect(await rig.pilot.run(request) == .done(nil))
        #expect(rig.brainTurns == 1)
        let saved = await rig.recipes.recipe(key: Recipe.key(for: request), app: Recipe.anyApp)
        #expect(saved?.app == Recipe.anyApp)
        #expect(saved?.steps == openNotesPlan.steps)

        // Switching to a totally different starting app (Safari) still replays the wildcard open_app-first recipe!
        rig.ax.front.set(safariApp)
        #expect(await rig.pilot.run(request) == .done(nil))
        #expect(rig.brainTurns == 1, "wildcard open_app recipe replays without calling Brain from Safari")
    }
}
