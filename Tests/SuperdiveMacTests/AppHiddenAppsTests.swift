import AppKit
import Foundation
import Synchronization
import Testing
import struct SuperdiveMac.KeyStore
import protocol SuperdiveMac.SecretStore
import struct SuperdiveCore.HiddenApp
import struct SuperdiveCore.HiddenAppInTheWay
import class SuperdiveCore.HiddenApps
import enum SuperdiveCore.HiddenAppsCommand
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.RequestOrigin
import struct SuperdiveCore.RemoteMacStatus
import struct SuperdiveCore.RemotePendingReview
import struct SuperdiveCore.PilotSettings
import struct SuperdiveCore.Step

private let signal = HiddenApp(bundleID: "org.whispersystems.signal-desktop", name: "Signal")
private let whatsApp = HiddenApp(bundleID: "net.whatsapp.WhatsApp", name: "WhatsApp")
private let onePassword = HiddenApp(bundleID: "com.1password.1password", name: "1Password")

/// What the hidden-app sentences do.
@Suite struct HiddenAppsVoiceTests {
    private func answer(_ sentence: String, hidden: [HiddenApp] = [], front: HiddenApp? = nil) -> HiddenAppsAnswer? {
        guard let command = HiddenAppsCommand.parse(sentence) else { return nil }
        return HiddenAppsAnswer.answer(to: command, in: HiddenAppsWords(of: sentence), hidden: hidden, front: front) { name in
            [signal, whatsApp, onePassword].first { $0.name.lowercased() == name }
        }
    }

    @Test func hidingWorksAtOnceInBothLanguages() {
        #expect(answer("Hide Signal from Superdive") == .hide([signal], reply: "Signal is hidden from Superdive now."))
        #expect(answer("Peida Signal Superdive'i eest") == .hide([signal], reply: "Signal on nüüd Superdive'i eest peidetud."))
        #expect(answer("Ära näita Signalit Superdive'ile") == .hide([signal], reply: "Signal on nüüd Superdive'i eest peidetud."))
        #expect(answer("hide Signal and WhatsApp from Superdive")
            == .hide([signal, whatsApp], reply: "Signal and WhatsApp are hidden from Superdive now."))
        #expect(answer("hide this app from Superdive", front: whatsApp)
            == .hide([whatsApp], reply: "WhatsApp is hidden from Superdive now."))
        #expect(answer("hide Signal from Superdive", hidden: [signal]) == .reply("Signal is already hidden from Superdive."))
    }

    /// Anyone in the room could say it, so it is never done on the words alone.
    @Test func showingAgainAlwaysAsks() {
        for sentence in ["stop hiding Signal", "unhide Signal", "show Signal to Superdive again", "lõpeta Signali peitmine",
                         "ära enam peida Signalit", "lase Superdive'il Signalit näha"] {
            #expect(answer(sentence, hidden: [signal, onePassword]) == .askToShow([signal]), "\(sentence)")
        }
    }

    @Test func wordsAboutSomethingElseGoOnAsARequest() {
        #expect(answer("unhide the sidebar", hidden: [signal]) == nil)
        #expect(answer("stop hiding the toolbar", hidden: [signal]) == nil)
        #expect(answer("stop hiding Signal") == nil, "not hidden from Superdive: macOS's own Hide, or something else")
        #expect(answer("ära peida enam menüüriba", hidden: [signal]) == nil)
    }

    @Test func anUnknownNameIsSaidPlainly() {
        #expect(answer("hide Foobar from Superdive") == .reply("There's no app called foobar on this Mac."))
        #expect(answer("peida Foobar Superdive'i eest") == .reply("Selles Macis pole rakendust nimega foobar."))
        #expect(answer("hide Signal and Foobar from Superdive")
            == .hide([signal], reply: "Signal is hidden from Superdive now. There's no app called foobar on this Mac."))
        #expect(answer("show Signal to Superdive again") == .reply("Signal isn't hidden from Superdive."))
    }

    @Test func theListIsShownAndNeverReadAloud() {
        #expect(answer("which apps are hidden from Superdive", hidden: [signal, onePassword])
            == .list("Hidden from Superdive: Signal, 1Password."))
        #expect(answer("which apps are hidden from Superdive") == .reply("No apps are hidden from Superdive."))
    }

    /// Read aloud, an answer goes to the voice service. That has heard the names in a spoken sentence, and no others.
    @Test func aNameIsReadAloudOnlyWhenItWasSaid() throws {
        for (sentence, whenSaid) in [("hide Signal from Superdive", true), ("peida Signal Superdive'i eest", true),
                                     ("stop hiding Signal", true), ("lõpeta Signali peitmine", true),
                                     ("hide this app from Superdive", false), ("peida see rakendus Superdive'i eest", false)] {
            let command = try #require(HiddenAppsCommand.parse(sentence), "\(sentence)")
            #expect(command.mayReadAnswerAloud(saidAloud: true) == whenSaid, "\(sentence)")
            #expect(!command.mayReadAnswerAloud(saidAloud: false), "\(sentence)")
        }
    }

    /// With On-Device recognition the sentence stayed on this Mac, and what was typed before Talk was pressed did too.
    @Test func onlyWhatElevenLabsHeardWasSaidToTheVoiceService() {
        for origin in [RequestOrigin.typed, .pushToTalk, .openMic, .cli, .agent, .later, .laterOverheard] {
            let aloud = origin == .openMic || origin == .pushToTalk
            #expect(HiddenAppsCommand.voiceServiceHeard(origin, typedPart: "", engine: .elevenLabs) == aloud, "\(origin)")
            #expect(!HiddenAppsCommand.voiceServiceHeard(origin, typedPart: "", engine: .local), "\(origin)")
            #expect(!HiddenAppsCommand.voiceServiceHeard(origin, typedPart: "hide Signal", engine: .elevenLabs), "\(origin)")
        }
    }

    @Test func superdiveItselfIsNotOnTheList() {
        let itself = HiddenApp(bundleID: "com.haugas.superdive", name: "Superdive")
        #expect(answer("hide this app from Superdive", front: itself)
            == .reply("Superdive already leaves its own windows out of what it looks at."))
    }
}

/// What the paired phone gets over the local network.
@Suite struct HiddenAppsOnThePhoneTests {
    private func sent(_ status: RemoteMacStatus, hiding hidden: [HiddenApp] = [signal, whatsApp], showed: Bool = false) -> RemoteMacStatus {
        status.leavingOut(hidden, showedHiddenApp: showed)
    }

    @Test func theAppInFrontHasNoNameWhenItIsHidden() {
        #expect(sent(RemoteMacStatus(frontmostApp: "Signal")).frontmostApp == nil)
        #expect(sent(RemoteMacStatus(frontmostApp: "\u{200E}WhatsApp")).frontmostApp == nil, "it starts its name with an invisible mark")
        #expect(sent(RemoteMacStatus(frontmostApp: "Notes")).frontmostApp == "Notes")
        #expect(sent(RemoteMacStatus(frontmostApp: "Signal"), hiding: []).frontmostApp == "Signal")
    }

    /// Superdive's own sentences name hidden apps to the user at the Mac.
    @Test(arguments: [
        ("Signal is in the way, and it is hidden from Superdive.", "A hidden app is in the way, and it is hidden from Superdive."),
        ("Hidden from Superdive: Signal, WhatsApp.", "Hidden from Superdive: a hidden app, a hidden app."),
        ("Superdive ei näe Signalit.", "Superdive ei näe a hidden app."),
        ("Your call has no signal, and Signals is a book.", "Your call has no signal, and a hidden app is a book."),
        ("MySignal is another app.", "MySignal is another app."),
        ("Done.", "Done."),
    ])
    func noSentenceNamesOne(text: String, expected: String) {
        let status = RemoteMacStatus(activeRequest: "open Signal", lastReply: text, lastError: text,
                                     pendingReview: RemotePendingReview(summary: text, app: "Signal", warning: text))
        let phone = sent(status)
        #expect(phone.lastReply == expected)
        #expect(phone.lastError == expected)
        #expect(phone.pendingReview?.summary == expected)
        #expect(phone.pendingReview?.warning == expected)
        #expect(phone.pendingReview?.app == nil)
        #expect(phone.activeRequest == "open Signal", "the user's own words")
        #expect(sent(status, hiding: []) == status)
    }

    /// An answer read out of a hidden app has more in it than a name.
    @Test func theAnswerOfATaskLetSeeOneStaysOnTheMac() {
        let phone = sent(RemoteMacStatus(lastReply: "Anna: see you at six", lastError: nil), showed: true)
        #expect(phone.lastReply == RemoteMacStatus.answerStays)
        #expect(phone.lastError == nil)
        #expect(sent(RemoteMacStatus(lastError: "No message from Anna"), showed: true).lastError == RemoteMacStatus.answerStays)
        #expect(sent(RemoteMacStatus(), showed: true).lastReply == nil, "nothing to say yet")
    }

    @Test func theStatusIsMadeWithoutTheAppALastStepOpened() throws {
        let model = try AppSource("Sources/Superdive/AppModel.swift")
        let body = try #require(model.body(of: "func buildRemoteMacStatus() -> RemoteMacStatus"))
        let code = body.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        #expect(!code.contains("hud.appName"))
        #expect(code.contains("return hud.phoneStatus("))
        let phone = try AppSource("Sources/Superdive/HUD/HUDModel+Phone.swift")
        #expect(try #require(phone.body(of: "func phoneStatus("))
            .contains("leavingOut(settings.app.hiddenApps, showedHiddenApp: showsHiddenAppsAnswer)"))
    }
}

/// Settings › Hidden apps.
@Suite struct HiddenAppsListTests {
    let installed = ["com.apple.Terminal": "Terminal", "com.apple.Passwords": "Passwords", "com.1password.1password": "1Password",
                     "com.dashlane.dashlanephonefinal": "Dashlane"]

    @Test func oneListWithBothSwitches() throws {
        let rows = HiddenAppsList.rows(hidden: [signal, onePassword], sensitive: ["com.example.bank"], added: [whatsApp],
                                       installed: installed)
        #expect(rows.map(\.app.name) == ["1Password", "com.example.bank", "Dashlane", "Passwords", "Signal", "Terminal", "WhatsApp"])
        func row(_ name: String) throws -> HiddenAppsList.Row { try #require(rows.first { $0.app.name == name }) }
        let manager = try row("1Password"), hiddenOnly = try row("Signal"), terminal = try row("Terminal")
        let bank = try row("com.example.bank"), neither = try row("WhatsApp")
        #expect(manager.neverShow && manager.alwaysAsk && manager.asksAnyway)
        #expect(hiddenOnly.neverShow && !hiddenOnly.alwaysAsk)
        #expect(!terminal.neverShow && terminal.asksAnyway)
        #expect(!bank.neverShow && bank.alwaysAsk && !bank.asksAnyway)
        #expect(!neither.neverShow && !neither.alwaysAsk)
    }

    @Test func theSwitchesChangeTheirOwnListOnly() {
        #expect(HiddenAppsList.hiding(signal, true, in: []) == [signal])
        #expect(HiddenAppsList.hiding(signal, true, in: [signal]) == [signal])
        #expect(HiddenAppsList.hiding(signal, false, in: [signal, whatsApp]) == [whatsApp])
        #expect(HiddenAppsList.asking(signal, true, in: ["a.b"]) == ["a.b", signal.bundleID])
        #expect(HiddenAppsList.asking(signal, false, in: ["a.b", signal.bundleID]) == ["a.b"])
    }

    @Test func passwordManagersOnThisMacAreSuggestedUntilHidden() {
        #expect(HiddenAppsList.suggestions(hidden: [], installed: installed).map(\.name) == ["Passwords", "1Password", "Dashlane"])
        #expect(HiddenAppsList.suggestions(hidden: [onePassword], installed: installed).map(\.name) == ["Passwords", "Dashlane"])
        #expect(HiddenAppsList.suggestions(hidden: [], installed: [:]).isEmpty)
    }

    /// An app the user adds is asked about as the built-in ones are.
    @Test func anAddedAppIsAlwaysAskedAbout() {
        var settings = PilotSettings()
        settings.sensitiveApps = HiddenAppsList.asking(signal, true, in: settings.sensitiveApps)
        #expect(settings.sensitiveApps == PilotSettings.builtInSensitiveApps + [signal.bundleID])
    }

    @Test func settingsSayWhatHidingCannotDo() {
        #expect(HiddenAppsList.footer.contains("A website can't be hidden"))
        #expect(HiddenAppsList.footer.contains("notifications"))
    }

    @MainActor
    @Test func theListIsSavedAndOlderSettingsHaveNone() throws {
        let suite = "superdive.tests.hidden.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(#"{"showInDock":true}"#.utf8), forKey: SettingsStore.Keys.app)
        let store = SettingsStore(defaults: defaults)
        #expect(store.app.showInDock && store.app.hiddenApps.isEmpty)
        store.app.hiddenApps = [signal]
        #expect(SettingsStore(defaults: defaults).app.hiddenApps == [signal])
        // The command-line tool reads the same list from the same place.
        #expect(HiddenApps.saved(in: defaults.data(forKey: SettingsStore.Keys.app)) == [signal])
        // One entry this build can't read doesn't show the others again.
        defaults.set(Data(#"{"hiddenApps":[3,{"bundleID":"net.whatsapp.WhatsApp","name":"WhatsApp"}]}"#.utf8),
                     forKey: SettingsStore.Keys.app)
        #expect(SettingsStore(defaults: defaults).app.hiddenApps == [whatsApp])
    }
}

@MainActor
@Suite struct HiddenAppsCardTests {
    let session = HUDTestSession()

    private func card(_ kind: ForegroundRequest.Kind) throws -> ReviewSummary {
        let hud = HUDModel(session: session, settings: SettingsStore(
            defaults: MemoryDefaults(suiteName: "superdive.tests.hiddencard.\(UUID().uuidString)")!))
        hud.autoHides = false
        hud.endTyping = { _ in }
        session.confirmMode = .countdown(.seconds(8))
        session.foregroundRequest = ForegroundRequest(step: Step(kind: .click, target: "the Send button"), app: "Signal",
                                                      reason: "", kind: kind)
        [PilotEvent.state(.routing), .state(.confirming)].forEach(hud.apply)
        #expect(hud.phase == .needsYou)
        #expect(hud.countdown == nil)
        return try #require(hud.activeReview)
    }

    @Test func theCardSaysWhatIsAsked() throws {
        let wanted = try card(.allowHidden(inTheWay: false))
        #expect(wanted.title == "Signal is hidden from Superdive. Allow it for this task?")
        #expect(wanted.approve == "Allow for this task" && wanted.cancel == "Keep hidden")
        #expect(try card(.allowHidden(inTheWay: true)).title
            == "Signal is in the way, and it is hidden from Superdive. Allow it for this task?")
        let again = try card(.showAgain)
        #expect(again.title == "Show Signal to Superdive again?")
        #expect(again.approve == "Show again" && again.cancel == "Keep hidden")
    }

    @Test func theGateWaitsForAnAnswerAndSilenceMeansNo() async {
        let gate = ReviewGate()
        let asked = Mutex<[ForegroundRequest]>([])
        gate.onBringForward = { _, request in asked.withLock { $0.append(request) } }
        let step = Step(kind: .openApp, app: "Signal")
        let first = Task { await gate.allowHidden(step, HiddenAppInTheWay(app: signal, wanted: true)) }
        #expect(await Starved.eventually { gate.isPending })
        #expect(gate.mode(ofRequest: 1) == .explicit)
        gate.answer(true)
        #expect(await first.value)
        let second = Task { await gate.showAgain("Signal") }
        #expect(await Starved.eventually { gate.isPending })
        gate.cancel()
        #expect(await second.value == false)
        #expect(asked.withLock { $0.map(\.kind) } == [.allowHidden(inTheWay: false), .showAgain])
    }
}

private struct NoSecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

/// "Hide … from Superdive" through the session. Nothing here starts a task, a capture or an event tap.
@MainActor
@Suite struct HiddenAppsSessionTests {
    private struct Rig {
        let controller: LiveSessionController
        let settings: SettingsStore
        let hidden: HiddenApps
        let forgotten: ForgottenApps
        let events: EventLog
        let cleanup: () -> Void
    }

    private final class ForgottenApps: Sendable {
        let apps = Mutex<[HiddenApp]>([])
    }

    @MainActor private final class EventLog {
        var events: [PilotEvent] = []
        var replies: [String] { events.compactMap { if case .reply(let text) = $0 { text } else { nil } } }
    }

    private func rig(hiding saved: [HiddenApp] = []) throws -> Rig {
        let suite = "superdive.tests.hiddensession.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        settings.app.hiddenApps = saved
        let hidden = HiddenApps()
        let forgotten = ForgottenApps()
        let controller = LiveSessionController(
            settings: settings, keys: KeyStore(secrets: NoSecrets(), environment: [:], devFiles: []),
            warmUpServices: { _ in }, diagnostics: nil, hiddenApps: hidden, forgetSavedSteps: { apps in forgotten.apps.withLock { $0 += apps } }, signals: .quiet)
        let log = EventLog()
        let stream = controller.events
        let reading = Task { @MainActor in for await event in stream { log.events.append(event) } }
        return Rig(controller: controller, settings: settings, hidden: hidden, forgotten: forgotten, events: log) {
            reading.cancel()
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @Test func theSavedListHoldsBeforeAnythingElse() throws {
        let rig = try rig(hiding: [signal])
        defer { rig.cleanup() }
        #expect(rig.hidden.hides(signal.bundleID))
    }

    /// Calculator is on every Mac; nothing opens it here.
    @Test func hidingAnAppHoldsAtOnceIsSavedAndForgetsWhatWasKept() async throws {
        let rig = try rig()
        defer { rig.cleanup() }
        rig.controller.submit("Hide Calculator from Superdive")
        #expect(rig.hidden.hides("com.apple.calculator"), "before the call returns")
        #expect(rig.settings.app.hiddenApps.map(\.bundleID) == ["com.apple.calculator"])
        #expect(!rig.controller.hasTask)
        #expect(await Starved.eventually { rig.forgotten.apps.withLock { $0.map(\.bundleID) } == ["com.apple.calculator"] })
        #expect(await Starved.eventually { rig.events.replies == ["Calculator is hidden from Superdive now."] })
        rig.controller.submit("Peida Calculator Superdive'i eest")
        #expect(await Starved.eventually { rig.events.replies.last == "Calculator on juba Superdive'i eest peidetud." })
        #expect(rig.settings.app.hiddenApps.count == 1)
    }

    /// The hints an open microphone gave the voice service have the name in them, and go out again with each connection.
    @Test func hidingAnAppRenewsTheVoiceServicesHints() throws {
        let session = try AppSource("Sources/Superdive/Session/LiveSessionController.swift")
        let body = try #require(session.body(of: "func syncHiddenApps()"))
        #expect(body.contains("listener.wordsChanged()"))
    }

    @Test func aCorrectionDuringATaskAndTheOpenMicTakeThem() {
        #expect(LiveSessionController.allowsActiveTaskOpenMicSentence("hide Signal from Superdive", filterSideTalk: true))
        #expect(LiveSessionController.allowsActiveTaskOpenMicUtterance("peida Signal Superdive'i eest", probability: 0.5))
    }
}
