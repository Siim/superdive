import AppKit
import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

// The open mic's app logic (G7, G16), compiled in through the AppUIShared*.swift symlinks.

@Suite struct OpenMicListenStateTests {
    func openMic() -> ListenState {
        var state = ListenState()
        _ = state.open(staysOpen: true)
        _ = state.opened(1)
        return state
    }

    @Test func everySentenceRunsAndTheMicStaysOpen() {
        var state = openMic()
        _ = state.receive(.partial("open notes"), from: 1)
        let first = state.receive(.committed("Open Notes."), from: 1)
        #expect(first == "Open Notes.")
        #expect(state.micLive, "the open mic doesn't close with a sentence")
        #expect(state.partial.isEmpty)
        let second = state.receive(.committed("and make a new note called groceries"), from: 1)
        #expect(second == "and make a new note called groceries", "a follow-up is not dropped")
        #expect(state.phase == .live)
    }

    @Test func stopListeningAndSendStillEndsAfterTheLastSentence() {
        var state = openMic()
        _ = state.receive(.partial("open safari"), from: 1)
        _ = state.finish()
        let sentence = state.receive(.committed("Open Safari."), from: 1)
        #expect(sentence == "Open Safari.")
        #expect(!state.micLive)
    }

    @Test func aDroppedSocketIsNotTheEndButARejectedKeyIs() {
        var state = openMic()
        _ = state.receive(.partial("open the"), from: 1)
        _ = state.receive(.error(.connection, ""), from: 1)
        #expect(state.partial.isEmpty, "the lost words' partial goes")
        #expect(state.micLive)
        _ = state.receive(.error(.transcriber, "hiccup"), from: 1)
        let quiet = state.ended(1)
        #expect(quiet == .nothingHeard, "an open mic that carried on through a hiccup doesn't end in failure")

        var rejected = openMic()
        _ = rejected.receive(.error(.auth, "bad key"), from: 1)
        let ending = rejected.ended(1)
        #expect(ending == .failed(.rejectedKey))
    }

    @Test func whatTalkAgainCommitsIsExplicit() {
        var state = openMic()
        _ = state.receive(.partial("what time is dinner"), from: 1)
        let said = state.take(.committed("What time is dinner?"), from: 1)
        #expect(said == .sentence("What time is dinner?", explicit: false), "the open mic heard it on its own")
        _ = state.receive(.partial("what time is dinner"), from: 1)
        _ = state.finish() // "Stop listening and send"
        let sent = state.take(.committed("What time is dinner?"), from: 1)
        #expect(sent == .sentence("What time is dinner?", explicit: true))

        var idle = openMic()
        _ = idle.receive(.partial("and in other news"), from: 1)
        _ = idle.idle(1)
        #expect(!idle.finishAsked, "closing for silence is not the user sending")
        var next = openMic()
        _ = next.finish()
        _ = next.ended(1)
        _ = next.open(staysOpen: true)
        #expect(!next.finishAsked, "a new session starts unasked")
    }

    @Test func theOpenMicsWordsLostWithoutACommitAreSaid() {
        var state = openMic()
        _ = state.receive(.partial("click the settings icon in the toolbar"), from: 1)
        #expect(state.take(.partial(""), from: 1) == .wordsLost, "an echo dropped, or a socket lost")
        _ = state.receive(.partial("open the"), from: 1)
        #expect(state.take(.error(.connection, ""), from: 1) == .wordsLost, "an error took the socket")
        #expect(state.take(.partial(""), from: 1) == .nothing, "nothing was showing")
        _ = state.receive(.partial("open"), from: 1)
        #expect(state.take(.partial("open Safari"), from: 1) == .nothing)
        #expect(state.take(.committed(""), from: 1) == .nothing, "an empty commit keeps the words")
        #expect(state.take(.committed("Open Safari."), from: 1) == .sentence("Open Safari.", explicit: false))
        var pushToTalk = ListenState()
        _ = pushToTalk.open()
        _ = pushToTalk.opened(1)
        _ = pushToTalk.receive(.partial("open the"), from: 1)
        #expect(pushToTalk.take(.partial(""), from: 1) == .nothing, "push to talk's session ending says so")
    }

    @Test func pushToTalkIsUnchanged() {
        var state = ListenState()
        _ = state.open()
        _ = state.opened(1)
        let sentence = state.receive(.committed("open Safari"), from: 1)
        #expect(sentence == "open Safari")
        #expect(!state.micLive)
        #expect(!state.staysOpen)
    }

    @Test func idleEndsAnOpenMicEvenWhileSomeoneTalksOn() {
        var state = openMic()
        _ = state.receive(.partial("and in other news tonight"), from: 1)
        let whileTalking = state.idle(1)
        #expect(whileTalking, "a TV talking on doesn't hold the open mic past its minute")
        #expect(state.partial.isEmpty, "its words go")
        #expect(state.phase == .finishing)
        var quiet = openMic()
        let idle = quiet.idle(1)
        #expect(idle)
        #expect(VoiceRouting.openMicIdle == .seconds(60))

        var pushToTalk = ListenState()
        _ = pushToTalk.open()
        _ = pushToTalk.opened(1)
        _ = pushToTalk.receive(.partial("open saf"), from: 1)
        let mid = pushToTalk.idle(1)
        #expect(!mid, "push to talk's words showing are Scribe's to commit")
    }
}

@Suite struct VoiceRoutingTests {
    @Test func talkMutesTheOpenMicAndNeverStopsATask() {
        #expect(VoiceRouting.talk(mode: .openMic, micLive: true, taskActive: true) == .mute)
        #expect(VoiceRouting.talk(mode: .openMic, micLive: false, taskActive: true) == .unmute)
        #expect(VoiceRouting.talk(mode: .wakePhrase, micLive: true, taskActive: false) == .mute)
        #expect(VoiceRouting.talk(mode: .pushToTalk, micLive: false, taskActive: true) == .correct,
                "push to talk during a task listens for a correction; only Escape twice and Stop stop a task")
        #expect(VoiceRouting.talk(mode: .pushToTalk, micLive: true, taskActive: true) == .finish)
        #expect(VoiceRouting.talk(mode: .pushToTalk, micLive: false, taskActive: false) == .listen)
        #expect(VoiceRouting.talk(mode: .pushToTalk, micLive: false, taskActive: true, composing: true) == .switchToVoice,
                "Talk while typing a correction switches to voice instead of stopping the task")
        #expect(VoiceRouting.talk(mode: .openMic, micLive: false, taskActive: false, composing: true) == .switchToVoice)
    }

    @Test func onlyAPushToTalkPressThatOpenedTheMicHoldsToTalk() {
        #expect(VoiceRouting.holdsToTalk(.listen, mode: .pushToTalk))
        #expect(VoiceRouting.holdsToTalk(.correct, mode: .pushToTalk))
        #expect(VoiceRouting.holdsToTalk(.switchToVoice, mode: .pushToTalk))
        #expect(!VoiceRouting.holdsToTalk(.finish, mode: .pushToTalk), "the press that sent has nothing left to send")
        #expect(!VoiceRouting.holdsToTalk(.unmute, mode: .openMic), "the open mic's Talk only mutes and unmutes")
        #expect(!VoiceRouting.holdsToTalk(.switchToVoice, mode: .openMic))
        #expect(!VoiceRouting.holdsToTalk(.unmute, mode: .wakePhrase))
    }

    @Test func aPressHeldPastTheThresholdSendsOnReleaseAndATapDoesnt() {
        let start = ContinuousClock.now
        var hold = TalkHold()
        hold.pressed(at: start, holds: true)
        let tap = hold.released(at: start + .milliseconds(150))
        #expect(!tap, "a quick tap leaves the mic open for the second press")
        hold.pressed(at: start + .seconds(1), holds: true)
        let held = hold.released(at: start + .milliseconds(1_600))
        #expect(held, "held while speaking: letting go sends")
        let again = hold.released(at: start + .milliseconds(1_700))
        #expect(!again, "one release sends once")
        hold.pressed(at: start + .seconds(2), holds: true)
        let atThreshold = hold.released(at: start + .seconds(2) + TalkHold.threshold)
        #expect(!atThreshold, "only longer than the threshold")
        #expect(TalkHold.threshold == .milliseconds(400))
    }

    @Test func aPressThatDidntOpenTheMicNeverSendsOnRelease() {
        let start = ContinuousClock.now
        var hold = TalkHold()
        hold.pressed(at: start, holds: false)
        let release = hold.released(at: start + .seconds(2))
        #expect(!release)
        let unpaired = hold.released(at: start + .seconds(3))
        #expect(!unpaired, "a release with no press")
    }

    @Test func aReleaseThatNeverCameDoesntHoldUpTheNextPress() {
        let start = ContinuousClock.now
        var hold = TalkHold()
        hold.pressed(at: start, holds: true) // its release was lost (the shortcut was being re-recorded)
        hold.pressed(at: start + .seconds(5), holds: false) // Talk again: it sends by itself
        let afterSend = hold.released(at: start + .seconds(6))
        #expect(!afterSend)
        hold.pressed(at: start + .seconds(10), holds: true)
        let tap = hold.released(at: start + .seconds(10) + .milliseconds(100))
        #expect(!tap, "a fresh tap, timed from its own press")
    }

    @Test func theOpenMicChecksEverySentenceExceptStopAndWait() {
        #expect(VoiceRouting.route("Open Notes.", mode: .openMic, busy: false) == .check("Open Notes."))
        #expect(VoiceRouting.route("actually make it about snow", mode: .openMic, busy: true)
            == .check("actually make it about snow"), "a correction while the task runs")
        #expect(VoiceRouting.route("Stop!", mode: .openMic, busy: true) == .control(.stop))
        #expect(VoiceRouting.route("hold on", mode: .openMic, busy: true) == .control(.pause))
        #expect(VoiceRouting.route("Stop.", mode: .openMic, busy: false) == .ignore, "nothing to stop")
        #expect(VoiceRouting.route("  ", mode: .openMic, busy: false) == .ignore)
    }

    @Test func theWakePhraseIsRequiredAndStripped() {
        #expect(VoiceRouting.route("Superdive, open Notes", mode: .wakePhrase, busy: false) == .run("open Notes"))
        #expect(VoiceRouting.route("what time is dinner?", mode: .wakePhrase, busy: false) == .ignore)
        #expect(VoiceRouting.route("Superdive stop", mode: .wakePhrase, busy: true) == .control(.stop))
        #expect(VoiceRouting.route("stop", mode: .wakePhrase, busy: true) == .control(.stop), "stopping never needs it")
    }

    @Test func stopOrWaitWithNoTaskOnlyHoldsBackTheChecksAndKeepsTheMic() {
        // A sentence is still being checked and no task runs: "stop" (to someone, or from a video) cancels the checks,
        // it never closes the open mic.
        #expect(VoiceRouting.heard("stop", mode: .openMic, taskRunning: false, checking: true) == .cancelChecks)
        #expect(VoiceRouting.heard("wait", mode: .openMic, taskRunning: false, checking: true) == .cancelChecks)
        #expect(VoiceRouting.heard("stop", mode: .openMic, taskRunning: false, checking: false) == .ignore)
        #expect(VoiceRouting.heard("stop", mode: .openMic, taskRunning: true, checking: false) == .stopTask)
        #expect(VoiceRouting.heard("hold on", mode: .openMic, taskRunning: true, checking: true) == .pauseTask)
        #expect(VoiceRouting.heard("cancel", mode: .pushToTalk, taskRunning: true, checking: false) == .stopTask)
        #expect(VoiceRouting.heard("open Notes", mode: .openMic, taskRunning: false, checking: true) == .check("open Notes"))
    }

    @Test func whatTheUserSentRunsWithoutTheCheck() {
        // "Stop listening and send": the words were meant for Superdive.
        #expect(VoiceRouting.heard("what time is dinner", mode: .openMic, taskRunning: false, checking: false,
                                   explicit: true) == .run("what time is dinner"))
        #expect(VoiceRouting.heard("open Notes", mode: .wakePhrase, taskRunning: false, checking: false, explicit: true)
            == .run("open Notes"), "no name needed")
        #expect(VoiceRouting.heard("Superdive, open Notes", mode: .wakePhrase, taskRunning: false, checking: false,
                                   explicit: true) == .run("open Notes"))
        #expect(VoiceRouting.heard("stop", mode: .openMic, taskRunning: true, checking: false, explicit: true) == .stopTask)
        #expect(VoiceRouting.heard("stop", mode: .openMic, taskRunning: false, checking: false, explicit: true) == .ignore)
    }

    @Test func theOpenMicNeverAnswersAReviewOrResumesAPausedTask() {
        func request(running: Bool = true, paused: Bool = false, review: Bool = false, continues: Bool = false,
                     onItsOwn: Bool = true) -> VoiceRouting.SpokenRequest {
            VoiceRouting.spokenRequest(taskRunning: running, paused: paused, reviewWaiting: review, continues: continues,
                                       heardOnItsOwn: onItsOwn)
        }
        #expect(request() == .correct, "a running task is corrected without pausing")
        #expect(request(review: true) == .holdForReview, "\"okay, send it\" neither approves nor declines the card")
        #expect(request(paused: true, review: true) == .holdForReview)
        #expect(request(paused: true) == .correctPaused, "thinking aloud while in control doesn't resume the task")
        #expect(request(paused: true, onItsOwn: false) == .correct, "push to talk, the wake phrase, Talk again: as before")
        #expect(request(review: true, onItsOwn: false) == .correct)
        #expect(request(running: false) == .newTask)
        #expect(request(running: false, continues: true) == .continueLast)
        #expect(request(running: false, review: true) == .newTask)
    }

    @Test func onlyATaskThatEndedByItselfIsCarriedOn() {
        #expect(VoiceRouting.endedOnItsOwn(.done("Done."), stopping: false))
        #expect(VoiceRouting.endedOnItsOwn(.failed("No such app."), stopping: false))
        #expect(!VoiceRouting.endedOnItsOwn(.stopped("Stopped. Nothing sent."), stopping: false),
                "a declined review stops the run: the user ended it")
        #expect(!VoiceRouting.endedOnItsOwn(.done("Done."), stopping: true), "Stop")
        #expect(!VoiceRouting.endedOnItsOwn(nil, stopping: true))
        var spoken = SpokenInput()
        let start = ContinuousClock.now
        spoken.taskEnded(at: start, stopped: !VoiceRouting.endedOnItsOwn(.stopped("Stopped."), stopping: false))
        #expect(!spoken.continues("and then we'll go over the numbers", wasCorrection: false, at: start + .seconds(2)),
                "a declined send doesn't run again")
    }

    @Test func pushToTalkRunsWhatWasSaid() {
        #expect(VoiceRouting.route("open Notes", mode: .pushToTalk, busy: false) == .run("open Notes"))
        #expect(VoiceRouting.route("cancel", mode: .pushToTalk, busy: true) == .control(.stop))
    }

    @Test func lockAndSleepStopTheMicButUnlockNeverOpensIt() {
        #expect(VoiceRouting.stopsMic(.screenLocked))
        #expect(VoiceRouting.stopsMic(.willSleep))
        #expect(VoiceRouting.stopsMic(.screensDidSleep))
        #expect(!VoiceRouting.stopsMic(.screenUnlocked))
        #expect(!VoiceRouting.stopsMic(.didWake))
    }

    @Test func theLanguageIsExplicit() {
        #expect(VoiceRouting.languageCode(setting: "", preferred: ["et-EE", "en-US"]) == "et")
        #expect(VoiceRouting.languageCode(setting: "", preferred: ["en-GB"]) == "en")
        #expect(VoiceRouting.languageCode(setting: "auto", preferred: ["en-US"]) == nil)
        #expect(VoiceRouting.languageCode(setting: "DE", preferred: ["en-US"]) == "de")
        #expect(VoiceRouting.languageCode(setting: "", preferred: []) == nil)
    }

    @Test func secondaryLanguagesFollowPrimaryAndExcludeDuplicates() {
        #expect(VoiceRouting.secondaryLanguages(primarySetting: "et", secondarySetting: "en", preferred: ["en-US"]) == ["en"])
        #expect(VoiceRouting.secondaryLanguages(primarySetting: "", secondarySetting: "en", preferred: ["et-EE", "en-US"]) == ["en"])
        #expect(VoiceRouting.secondaryLanguages(primarySetting: "ET", secondarySetting: " EN ", preferred: ["en-US"]) == ["en"])
        #expect(VoiceRouting.secondaryLanguages(primarySetting: "", secondarySetting: "et", preferred: ["et-EE", "en-US"]).isEmpty)
        #expect(VoiceRouting.secondaryLanguages(primarySetting: "et", secondarySetting: "ET", preferred: ["en-US"]).isEmpty)
        #expect(VoiceRouting.secondaryLanguages(primarySetting: "auto", secondarySetting: "en", preferred: ["et-EE"]).isEmpty)
        #expect(VoiceRouting.secondaryLanguages(primarySetting: "", secondarySetting: "en", preferred: []).isEmpty)
        #expect(VoiceRouting.secondaryLanguages(primarySetting: "et", secondarySetting: "", preferred: ["et-EE"]).isEmpty)
        #expect(VoiceRouting.secondaryLanguages(primarySetting: "et", secondarySetting: "   ", preferred: ["et-EE"]).isEmpty)
        #expect(VoiceRouting.secondaryLanguages(primarySetting: "et", secondarySetting: "auto", preferred: ["et-EE"]).isEmpty)
    }

    @Test func pushToTalkWaitsLongerForAPauseThanTheOpenMic() {
        func config(_ staysOpen: Bool) -> ScribeConfig {
            VoiceRouting.micConfig(staysOpen: staysOpen, model: ServiceSettings().scribeModel, primarySetting: "et",
                                   secondarySetting: "en", preferred: ["en"])
        }
        #expect(config(true).vadSilenceThresholdSecs == 1.15 && config(false).vadSilenceThresholdSecs == 1.5)
        var same = config(false)
        same.vadSilenceThresholdSecs = 1.15
        #expect(same == config(true), "and nothing else")
    }

    @Test func openMicConfigUsesV3LiveMultilingualRulesAndProtectsV2() {
        let v3Auto = VoiceRouting.openMicConfig(
            model: ScribeConfig.v3LiveModel,
            primarySetting: "auto",
            secondarySetting: "en",
            preferred: ["et-EE"]
        )
        #expect(v3Auto.languageCode == nil)
        #expect(v3Auto.secondaryLanguages.isEmpty)
        #expect(v3Auto.multilangMode)
        #expect(v3Auto.commitStrategy == .turnPrediction)
        #expect(v3Auto.vadSilenceThresholdSecs == ScribeConfig.openMicSilence)

        let v3Bilingual = VoiceRouting.openMicConfig(
            model: ScribeConfig.v3LiveModel,
            primarySetting: "et",
            secondarySetting: "en",
            preferred: ["en-US"]
        )
        #expect(v3Bilingual.languageCode == "et")
        #expect(v3Bilingual.secondaryLanguages == ["en"])
        #expect(!v3Bilingual.multilangMode)

        let v3SystemBilingual = VoiceRouting.openMicConfig(
            model: ScribeConfig.v3LiveModel,
            primarySetting: "",
            secondarySetting: "en",
            preferred: ["et-EE", "en-US"]
        )
        #expect(v3SystemBilingual.languageCode == "et")
        #expect(v3SystemBilingual.secondaryLanguages == ["en"])
        #expect(!v3SystemBilingual.multilangMode)

        let v3Duplicate = VoiceRouting.openMicConfig(
            model: ScribeConfig.v3LiveModel,
            primarySetting: "et",
            secondarySetting: "et",
            preferred: ["et-EE"]
        )
        #expect(v3Duplicate.languageCode == "et")
        #expect(v3Duplicate.secondaryLanguages.isEmpty)
        #expect(!v3Duplicate.multilangMode)

        let v2Auto = VoiceRouting.openMicConfig(
            model: "scribe_v2_realtime",
            primarySetting: "auto",
            secondarySetting: "en",
            preferred: ["et-EE"]
        )
        #expect(v2Auto.languageCode == nil)
        #expect(v2Auto.secondaryLanguages.isEmpty)
        #expect(!v2Auto.multilangMode)

        let v2Bilingual = VoiceRouting.openMicConfig(
            model: "scribe_v2_realtime",
            primarySetting: "et",
            secondarySetting: "en",
            preferred: ["et-EE"]
        )
        #expect(v2Bilingual.languageCode == "et")
        #expect(v2Bilingual.secondaryLanguages.isEmpty)
        #expect(!v2Bilingual.multilangMode)
    }

    @Test func draftsAndSpokenWordsJoin() {
        #expect(VoiceRouting.join("open Safari and", " go to apple.com ") == "open Safari and go to apple.com")
        #expect(VoiceRouting.join("", "open Notes") == "open Notes")
        #expect(VoiceRouting.join("draft", "") == "draft")
        #expect(VoiceRouting.sameWords("open safari", "Open Safari."))
        #expect(!VoiceRouting.sameWords("open safari", "Open Safari and"))
        #expect(!VoiceRouting.sameWords("", ""))
    }

    @Test func commandDIsOnlyCommandD() {
        #expect(VoiceKeys.isCommandD(keyCode: 2, command: true, shift: false, option: false, control: false))
        #expect(!VoiceKeys.isCommandD(keyCode: 2, command: true, shift: true, option: false, control: false))
        #expect(!VoiceKeys.isCommandD(keyCode: 2, command: false, shift: false, option: false, control: false))
        #expect(!VoiceKeys.isCommandD(keyCode: 3, command: true, shift: false, option: false, control: false))
        #expect(VoiceKeys.switchShortcut.display == "⌘D")
        #expect(VoiceKeys.wantsGlobalSwitch(micLive: true, taskRunning: false))
        #expect(!VoiceKeys.wantsGlobalSwitch(micLive: false, taskRunning: false), "Finder's Duplicate works whenever the mic is off")
        #expect(!VoiceKeys.wantsGlobalSwitch(micLive: true, taskRunning: true),
                "a Command-D the Pilot presses reaches its app, not Superdive")
    }
}

@Suite struct VoicePreferencesTests {
    @Test func theOpenMicIsTheDefault() throws {
        #expect(AppPreferences().voiceMode == .openMic)
        #expect(AppPreferences().voiceLanguage == "")
        #expect(AppPreferences().secondaryVoiceLanguage == "")
        let older = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"showDebugStrip": true}"#.utf8))
        #expect(older.voiceMode == .openMic, "preferences saved before the open mic")
        #expect(older.secondaryVoiceLanguage == "", "older preferences without secondaryVoiceLanguage default to none")
        #expect(older.showDebugStrip)
        let unknown = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"voiceMode": "telepathy", "showDebugStrip": true}"#.utf8))
        #expect(unknown.voiceMode == .openMic)
        #expect(unknown.showDebugStrip, "an unknown mode doesn't lose the other preferences")
        var saved = AppPreferences()
        saved.voiceMode = .pushToTalk
        saved.voiceLanguage = "et"
        saved.secondaryVoiceLanguage = "en"
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(saved))
        #expect(decoded.voiceMode == .pushToTalk)
        #expect(decoded.voiceLanguage == "et")
        #expect(decoded.secondaryVoiceLanguage == "en")
    }

    @Test func secondaryVoiceLanguageDecodesBackwardCompatibly() throws {
        let legacy = try JSONDecoder().decode(
            AppPreferences.self,
            from: Data(#"{"voiceMode": "openMic", "voiceLanguage": "et"}"#.utf8)
        )
        #expect(legacy.voiceLanguage == "et")
        #expect(legacy.secondaryVoiceLanguage == "")

        let nullValue = try JSONDecoder().decode(
            AppPreferences.self,
            from: Data(#"{"voiceLanguage": "et", "secondaryVoiceLanguage": null}"#.utf8)
        )
        #expect(nullValue.voiceLanguage == "et")
        #expect(nullValue.secondaryVoiceLanguage == "")
    }
}

@MainActor
private func until(_ condition: () -> Bool) async {
    for _ in 0..<200 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
@Suite struct OpenMicHUDTests {
    let session = HUDTestSession()
    let hud: HUDModel
    let store: SettingsStore

    init() {
        store = SettingsStore(defaults: UserDefaults(suiteName: "superdive.tests.openmic.\(UUID().uuidString)")!)
        store.app.voiceMode = .openMic
        hud = HUDModel(session: session, settings: store)
        hud.endTyping = { [session] restore in session.calls.append("endTyping \(restore)") }
        session.micStaysOpen = true
    }

    @Test func theTasksStateShowsOverTheOpenMic() {
        session.micLive = true
        #expect(hud.phase == .listening, "nothing else to show: the HUD says it is listening")
        hud.apply(.state(.routing))
        hud.apply(.state(.acting))
        #expect(hud.phase == .acting, "the mic stays live under a running task")
        session.partialTranscript = "actually make it"
        #expect(hud.phase == .listening, "words being said show over the task")
        #expect(hud.stripText == "actually make it")
        let send = Step(kind: .key, keys: "return", risky: true)
        hud.apply(.confirm(send))
        hud.apply(.state(.confirming))
        #expect(hud.phase == .needsYou, "never over a review card")
    }

    @Test func pushToTalksListeningStillCoversEverything() {
        session.micStaysOpen = false
        session.micLive = true
        hud.apply(.state(.routing))
        hud.apply(.state(.acting))
        #expect(hud.phase == .listening)
    }

    @Test func talkMutesAndUnmutesWithoutPausing() {
        hud.apply(.state(.routing))
        hud.apply(.state(.acting))
        session.micLive = true
        hud.toggleListening()
        #expect(session.calls == ["mute"])
        #expect(!session.micLive)
        hud.toggleListening()
        hud.correctByVoice()
        #expect(session.calls == ["mute", "unmute"], "unmuting never pauses the task, and a live mic needs nothing")
    }

    @Test func voiceToTypingKeepsWhatWasSaid() {
        session.micLive = true
        session.partialTranscript = "open Safari and"
        hud.toggleVoiceAndTyping()
        #expect(hud.isComposing)
        #expect(hud.draft == "open Safari and")
        #expect(session.calls.first == "takeSpokenDraft")
        #expect(!session.micLive)
    }

    @Test func typingToVoiceKeepsTheDraftAndOpensTheMic() async {
        hud.beginComposing()
        hud.draft = "open Safari and"
        hud.toggleVoiceAndTyping()
        #expect(!hud.isComposing)
        #expect(hud.draft.isEmpty)
        await until { session.calls.contains("endTyping true") }
        #expect(session.calls == ["carry open Safari and", "startListening", "endTyping true"])
        #expect(session.micLive)
        // And back: the carried draft returns to the field with what was said since.
        session.micLive = true
        session.partialTranscript = "go to apple.com"
        hud.toggleVoiceAndTyping()
        #expect(hud.draft == "open Safari and go to apple.com")
    }

    @Test func theTalkButtonInTheFieldSwitchesInsteadOfStopping() {
        hud.beginComposing()
        hud.draft = "make a note"
        hud.toggleListening()
        #expect(!session.calls.contains("stop"))
        #expect(session.calls.contains("carry make a note"))
    }

    @Test func pushToTalksTalkButtonInTheFieldKeepsTheDraftToo() {
        store.app.voiceMode = .pushToTalk
        session.micStaysOpen = false
        hud.beginComposing()
        hud.draft = "open Safari and"
        hud.toggleListening()
        #expect(session.calls == ["carry open Safari and", "startListening"])
    }

    @Test func aDraftThatCantGoIntoVoiceStaysTheFields() {
        session.startFails = true // no ElevenLabs key
        hud.beginComposing()
        hud.draft = "open Safari and"
        hud.toggleVoiceAndTyping()
        #expect(!session.micLive)
        #expect(hud.draft == "open Safari and", "the next Type shows it again")
    }

    @Test func talkUnmutesTheOpenMicDuringATaskInsteadOfStoppingIt() {
        hud.apply(.state(.routing))
        hud.apply(.state(.acting))
        session.micLive = false // muted
        hud.talk()
        #expect(session.calls == ["unmute"], "the open mic's Talk never stops the task")
        hud.talk()
        #expect(session.calls == ["unmute", "mute"])
        // Push to talk with the mic closed: Talk pauses the task and listens for a correction. It never stops it.
        store.app.voiceMode = .pushToTalk
        session.micStaysOpen = false
        session.micLive = false
        hud.talk()
        #expect(session.calls == ["unmute", "mute", "pause", "startListening"])
        hud.talk()
        #expect(session.calls.last == "stopListening", "Talk again sends the correction")
        #expect(!session.calls.contains("stop"))
    }

    @Test func pushToTalksTalkPausesATaskStillBeingPrepared() {
        store.app.voiceMode = .pushToTalk
        session.micStaysOpen = false
        // Requested, but the Pilot's first state hasn't come yet.
        session.hasTask = true
        session.tasksStarted = 1
        hud.talk()
        #expect(session.calls == ["pause", "startListening"], "it doesn't start acting while the correction is said")
    }

    @Test func pushToTalkSendsWhenTalkIsLetGoAfterAHold() {
        store.app.voiceMode = .pushToTalk
        session.micStaysOpen = false
        let start = ContinuousClock.now
        hud.talkPressed(at: start)
        #expect(session.calls == ["startListening"])
        hud.talkReleased(at: start + .milliseconds(900))
        #expect(session.calls == ["startListening", "stopListening"], "held while speaking: letting go sends")
        #expect(session.holds == [true], "nothing else ends the request while the key is down")
    }

    @Test func pushToTalksQuickTapStillToggles() {
        store.app.voiceMode = .pushToTalk
        session.micStaysOpen = false
        let start = ContinuousClock.now
        hud.talkPressed(at: start)
        hud.talkReleased(at: start + .milliseconds(120))
        #expect(session.calls == ["startListening"], "a tap leaves the mic open")
        #expect(session.holds == [true, false], "and the request to end by itself")
        hud.talkPressed(at: start + .seconds(3))
        #expect(session.calls == ["startListening", "stopListening"], "the second press sends at once")
        hud.talkReleased(at: start + .seconds(4))
        #expect(session.calls == ["startListening", "stopListening"], "and its release does nothing more")
    }

    @Test func aHoldDuringATaskSendsTheCorrectionWithoutStoppingIt() {
        store.app.voiceMode = .pushToTalk
        session.micStaysOpen = false
        hud.apply(.state(.routing))
        hud.apply(.state(.acting))
        let start = ContinuousClock.now
        hud.talkPressed(at: start)
        hud.talkReleased(at: start + .seconds(2))
        #expect(session.calls == ["pause", "startListening", "stopListening"])
    }

    @Test func aReleaseAfterTheMicClosedDoesNothing() {
        store.app.voiceMode = .pushToTalk
        session.micStaysOpen = false
        let start = ContinuousClock.now
        hud.talkPressed(at: start)
        session.micLive = false // Escape twice dropped it
        hud.talkReleased(at: start + .seconds(2))
        #expect(session.calls == ["startListening"])
    }

    @Test func theOpenMicsReleaseNeverSendsOrMutes() {
        let start = ContinuousClock.now
        hud.talkPressed(at: start)
        #expect(session.calls == ["unmute"])
        hud.talkReleased(at: start + .seconds(2))
        #expect(session.calls == ["unmute"], "a long press still only unmutes")
        #expect(!session.holds.contains(true))
    }

    @Test func talkFromTheFieldSwitchesToVoice() {
        hud.beginComposing()
        hud.draft = "open Safari and"
        hud.talk()
        #expect(session.calls == ["carry open Safari and", "startListening"])
    }

    @Test func aDraftTheVoiceSessionDidntUseComesBackToTheField() {
        hud.beginComposing()
        hud.draft = "reply to Anna that I'll be 10 minutes late"
        hud.toggleVoiceAndTyping()
        #expect(session.micLive, "voice started")
        #expect(hud.draft.isEmpty)
        // Then it fails (no microphone, permission denied): the session hands the draft back.
        session.micLive = false
        let handBack = session.onDraftReturned
        #expect(handBack != nil, "the HUD takes drafts handed back")
        handBack?("reply to Anna that I'll be 10 minutes late")
        hud.beginComposing()
        #expect(hud.draft == "reply to Anna that I'll be 10 minutes late", "nothing the user typed is lost")
    }

    @Test func commandDDoesNothingWhenNeitherTypingNorListening() {
        hud.toggleVoiceAndTyping()
        #expect(session.calls.isEmpty)
        #expect(!hud.isComposing)
    }

    @Test func theOpenMicsNoticeShowsWhileListening() {
        session.micLive = true
        #expect(hud.stripText == HUDCopy.listening)
        session.notice = "Can't reach ElevenLabs. Check your internet connection."
        #expect(hud.stripText == "Can't reach ElevenLabs. Check your internet connection.")
        session.partialTranscript = "open"
        #expect(hud.stripText == "open")
    }

    @Test func theMeterStopsListeningAndSends() {
        session.micLive = true
        hud.stopListeningAndSend()
        #expect(session.calls == ["stopListening"])
    }

    @Test func theModeComesFromSettingsWhileTheMicIsOff() {
        session.micStaysOpen = false
        #expect(hud.openMic, "off: the setting says open mic")
        store.app.voiceMode = .pushToTalk
        #expect(!hud.openMic)
        session.micLive = true
        session.micStaysOpen = true
        #expect(hud.openMic, "live: the running session decides")
    }
}

@Suite struct OpenMicDecisionTests {
    let start = ContinuousClock.now

    @Test func planningAheadNeedsTheWakePhraseAndLeavesItOut() {
        #expect(VoiceRouting.planAhead("we should ship this on Friday", mode: .wakePhrase) == .none,
                "side talk on a call never starts capture or the Brain")
        #expect(VoiceRouting.planAhead("Superdive, open Safari and go", mode: .wakePhrase) == .plan("open Safari and go"),
                "planned as `run` gets it, without the name")
        #expect(VoiceRouting.planAhead("open Safari and go", mode: .openMic) == .afterCheck("open Safari and go"))
        #expect(VoiceRouting.planAhead("open Safari and go", mode: .pushToTalk) == .plan("open Safari and go"))
    }

    @Test func aSentenceJevCouldntAnswerForNeverRuns() {
        let context = AddressContext(utterance: "Press command W")
        #expect(!VoiceRouting.runsChecked(probability: nil, context: context), "a Jev blip doesn't let a video act")
        #expect(VoiceRouting.runsChecked(probability: 0.9, context: context))
        #expect(!VoiceRouting.runsChecked(probability: 0.4, context: context))
    }

    /// Without a Jev key only what directly follows an answer or a question runs without the name.
    @Test func withNobodyToAskOnlyAFollowUpToWhatWasJustShownRuns() {
        let context = AddressContext(utterance: "and in Fahrenheit")
        func runs(_ answer: String?, after seconds: Double, _ context: AddressContext) -> Bool {
            VoiceRouting.runsUnjudged(lastAnswer: answer.map { ($0, start) }, at: start + .seconds(seconds), context: context)
        }
        #expect(!runs(nil, after: 0, context), "nothing was shown")
        #expect(runs("It is 21 degrees.", after: 0, context))
        #expect(runs("It is 21 degrees.", after: 10, context))
        #expect(!runs("It is 21 degrees.", after: 10.5, context))
        #expect(runs("Which Anna do you mean?", after: 20, context), "a question waits longer for its reply")
        #expect(!runs("Which Anna do you mean?", after: 20.5, context))

        var onACall = context
        onACall.inCall = true
        #expect(!runs("Which Anna do you mean?", after: 1, onACall), "on a call the reply may be for the others")
        let zoom = AddressContext(utterance: "and in Fahrenheit", frontmostApp: "zoom.us", frontmostBundleID: "us.zoom.xos")
        #expect(!runs("Which Anna do you mean?", after: 1, zoom))

        for question in ["Which Anna?", "Kas saadan ära? ", "Did you mean \"Anna Tamm?\"", "Send it now?)", "**Which one?**"] {
            #expect(VoiceRouting.asksBack(question), "\(question)")
        }
        for answer in ["Done.", "Is it done? Yes.", "", "?!", "It asked: which one"] {
            #expect(!VoiceRouting.asksBack(answer), "\(answer)")
        }
    }

    @Test func aCancelledCheckRunsNothing() {
        var spoken = SpokenInput()
        let first = spoken.checkStarted()
        #expect(spoken.checking)
        spoken.cancelChecks() // Stop, mute, the screen locking, typing
        #expect(!spoken.checking, "\"stop\" no longer has a check to cancel")
        let resolved = spoken.checkFinished(first)
        #expect(!resolved, "the sentence said before doesn't start a task after")
        let second = spoken.checkStarted()
        let fresh = spoken.checkFinished(second)
        #expect(fresh)
        #expect(!spoken.checking)
    }

    @Test func stopDropsWhatWasCommittedOnItsWayAndTheDraft() {
        var spoken = SpokenInput()
        spoken.carry("reply to Anna that the contract is cancelled")
        let check = spoken.checkStarted()
        spoken.stopped(at: start)
        #expect(spoken.draft.isEmpty, "the typed draft doesn't wait for a later request")
        let resolved = spoken.checkFinished(check)
        #expect(!resolved)
        #expect(spoken.saidBeforeStop(committedAt: start + .milliseconds(200)))
        #expect(!spoken.saidBeforeStop(committedAt: start + .milliseconds(600)), "new speech commits later than this")
        #expect(spoken.request(saying: "open Safari") == "open Safari")
    }

    @Test func aCarriedDraftGoesInFrontOnceAndIsHandedBack() {
        var spoken = SpokenInput()
        spoken.carry(" open Safari and ")
        #expect(spoken.request(saying: "go to apple.com") == "open Safari and go to apple.com")
        #expect(spoken.request(saying: "scroll down") == "scroll down", "used up")
        spoken.carry("make a note")
        #expect(spoken.takeDraft() == "make a note")
        #expect(spoken.draft.isEmpty)
        spoken.carry("make a note")
        spoken.dropDraft() // the session ended without a sentence
        #expect(spoken.request(saying: "open Notes") == "open Notes")
    }

    @Test func aFollowUpJustAfterATaskCarriesItOn() {
        var spoken = SpokenInput()
        #expect(!spoken.continues("And make a new note called groceries.", wasCorrection: false, at: start),
                "no task yet")
        spoken.taskEnded(at: start, stopped: false)
        let soon = start + .seconds(4)
        #expect(spoken.continues("And make a new note called groceries.", wasCorrection: false, at: soon))
        #expect(spoken.continues("then search for weather", wasCorrection: false, at: soon))
        #expect(spoken.continues("After that, open Mail", wasCorrection: false, at: soon))
        #expect(!spoken.continues("Open Safari.", wasCorrection: false, at: soon), "a new request")
        #expect(!spoken.continues("Android is fine", wasCorrection: false, at: soon), "a word, not the joining and")
        #expect(spoken.continues("actually make it about snow", wasCorrection: true, at: soon),
                "a correction checked while the task ran")
        #expect(!spoken.continues("and make a note", wasCorrection: false, at: start + .seconds(11)), "too late")
        spoken.taskEnded(at: start, stopped: true)
        #expect(!spoken.continues("and make a note", wasCorrection: true, at: soon), "after Stop it's a new task")
    }
}

@MainActor
@Suite struct OpenMicFieldTests {
    @Test func wordsCarriedIntoTheFieldAreNotSelected() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 40), styleMask: .borderless,
                              backing: .buffered, defer: true) // never shown
        let field = GrowingTextField()
        field.stringValue = "Open Safari and"
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        GrowingTextField.placeCaretAtEnd(of: field)
        let editor = try #require(field.currentEditor())
        #expect(editor.selectedRange == NSRange(location: 15, length: 0),
                "typing goes after the spoken words instead of replacing them")
    }
}

private actor KeytermTestMic: AudioCaptureSource {
    private var chunks: AsyncStream<Data>.Continuation?

    func start() async throws -> AudioCapture {
        stop()
        let (chunkStream, chunks) = AsyncStream.makeStream(of: Data.self)
        let (levels, levelSink) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        levelSink.finish()
        self.chunks = chunks
        return AudioCapture(chunks: chunkStream, levels: levels)
    }

    func stop() {
        chunks?.finish()
        chunks = nil
    }

    func feed() { chunks?.yield(Data(repeating: 1, count: 1280)) }
}

private actor KeytermTestSocket: SpeechSession {
    nonisolated let events: AsyncStream<TranscriptEvent>
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    let config: ScribeConfig

    init(config: ScribeConfig) {
        self.config = config
        (events, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self)
    }

    func connect() async throws {
        continuation.yield(.started)
    }

    func send(pcm: Data) async {}
    func commit() async {}
    func close() async { continuation.finish() }
    func drop() { continuation.finish() }
}

private actor KeytermSocketRecorder {
    private(set) var sockets: [KeytermTestSocket] = []

    func make(_ config: ScribeConfig) -> KeytermTestSocket {
        let socket = KeytermTestSocket(config: config)
        sockets.append(socket)
        return socket
    }
}

@Suite struct EarsDynamicKeytermsTests {
    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + Starved.patience
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    @Test func updateKeytermsReplacesUnusedSpareAndAppliesToReconnect() async throws {
        let mic = KeytermTestMic()
        let recorder = KeytermSocketRecorder()
        let ears = Ears(microphone: mic, computer: KeytermTestMic()) { config in
            await recorder.make(config)
        }

        let stream = try await ears.listen(keyterms: ["Superdive", "Mail"])
        let drain = Task { for await _ in stream {} }
        defer { drain.cancel() }

        #expect(await recorder.sockets.count == 1)
        #expect(await recorder.sockets.first?.config.keyterms == ["Superdive", "Mail"])

        // Updating before first speech drops the stale spare so first speech connects with new keyterms.
        await ears.updateKeyterms(["Superdive", "Mail", "Tallinn"])
        await mic.feed()
        #expect(await waitUntil { await ears.isMicSocketOpen })
        let firstConnected = try #require(await recorder.sockets.last)
        #expect(firstConnected.config.keyterms == ["Superdive", "Mail", "Tallinn"])

        // Updating while a socket is open persists for the next reconnect after a drop.
        await ears.updateKeyterms(["Superdive", "Tartu"])
        await firstConnected.drop()
        #expect(await waitUntil { await !ears.isMicSocketOpen })
        await mic.feed()
        #expect(await waitUntil { await ears.isMicSocketOpen })
        let reconnected = try #require(await recorder.sockets.last)
        #expect(reconnected.config.keyterms == ["Superdive", "Tartu"])

        await ears.stopListening(flush: false)
        await drain.value
    }
}

private actor SpeechStartTestMic: AudioCaptureSource {
    private var chunks: AsyncStream<Data>.Continuation?
    private var voice: AsyncStream<VoiceActivity>.Continuation?

    func start() async throws -> AudioCapture {
        stop()
        let (chunkStream, chunks) = AsyncStream.makeStream(of: Data.self)
        let (levels, levelSink) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        levelSink.finish()
        let (voiceStream, voice) = AsyncStream.makeStream(of: VoiceActivity.self)
        self.chunks = chunks
        self.voice = voice
        return AudioCapture(chunks: chunkStream, levels: levels, voice: voiceStream)
    }

    func stop() {
        chunks?.finish()
        voice?.finish()
        chunks = nil
        voice = nil
    }

    func signal(_ activity: VoiceActivity) {
        voice?.yield(activity)
    }
}

private final class SpeechStartMemorySecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

private struct SpeechStartNoApps: AppCatalog {
    func appNames() async -> [String] { [] }
}

@MainActor
@Suite struct Wave2BOpenMicRegressionTests {
    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + Starved.patience
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    @Test func listenerOnSpeechStartFiresOnArmedToStreamingTransition() async throws {
        let suite = "superdive.tests.wave2b.speechstart.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = SettingsStore(defaults: defaults)
        settings.app.voiceMode = .openMic
        let keys = KeyStore(secrets: SpeechStartMemorySecrets(), environment: ["ELEVENLABS_API_KEY": "test-key"], devFiles: [])
        let mic = SpeechStartTestMic()
        let ears = Ears(microphone: mic, computer: SpeechStartTestMic()) { config in
            KeytermTestSocket(config: config)
        }
        let listener = Listener(ears: ears, keys: keys, settings: settings, apps: SpeechStartNoApps())
        var speechStarts = 0
        listener.onSpeechStart = { speechStarts += 1 }

        #expect(listener.start() == nil)
        #expect(await waitUntil { await ears.isListening })
        // `.off -> .armed` must NOT fire `onSpeechStart`.
        try? await Task.sleep(for: .milliseconds(30))
        #expect(speechStarts == 0)

        // `.armed -> .streaming` MUST fire `onSpeechStart`.
        await mic.signal(.gateOpened)
        #expect(await waitUntil { speechStarts == 1 })

        // Returning to `.armed` then opening gate again fires a second `onSpeechStart`.
        await mic.signal(.gateClosed)
        #expect(await waitUntil { !listener.streaming })
        await mic.signal(.gateOpened)
        #expect(await waitUntil { speechStarts == 2 })

        _ = listener.stop()
        #expect(await waitUntil { await !ears.isListening })

        // Push-to-Talk start fires `onSpeechStart` immediately on press.
        settings.app.voiceMode = .pushToTalk
        #expect(listener.start() == nil)
        #expect(speechStarts == 3)
        _ = listener.stop()
    }

    @Test func activeTaskSingleWordNoiseDoesNotInterruptWhileExplicitStopInterruptsImmediately() {
        // Explicit single-word control interrupts ALWAYS remain instant in VoiceRouting and active-task guards.
        for control in ["stop", "Stop!", "wait", "pause", "cancel", "peata", "oota"] {
            let routed = VoiceRouting.heard(control, mode: .openMic, taskRunning: true, checking: false)
            #expect(routed == .stopTask || routed == .pauseTask, "\(control) must route immediately")
            #expect(LiveSessionController.allowsActiveTaskOpenMicSentence(control, filterSideTalk: true))
            #expect(LiveSessionController.allowsActiveTaskOpenMicSentence(control, filterSideTalk: false))
            #expect(LiveSessionController.allowsActiveTaskOpenMicUtterance(control, probability: 0.45))
        }

        // Pure 1-word backchannel/filler noise is dropped immediately (never cancels Brain Turn 1).
        for filler in ["okay", "yeah", "uh", "hmm", "thanks", "well", "(coughing)", "just"] {
            #expect(!LiveSessionController.allowsActiveTaskOpenMicSentence(filler, filterSideTalk: true),
                    "filler '\(filler)' must be dropped during an active task")
            #expect(!LiveSessionController.allowsActiveTaskOpenMicUtterance(filler, probability: 0.52))
            #expect(!LiveSessionController.allowsActiveTaskOpenMicUtterance(filler, probability: 0.90))
        }

        // Low-confidence 1-word trailing noise (`p=520/450` from live logs) is rejected during an active task.
        #expect(!LiveSessionController.allowsActiveTaskOpenMicUtterance("hello", probability: 0.52))
        #expect(!LiveSessionController.allowsActiveTaskOpenMicUtterance("actually mail", probability: 0.52))
        #expect(!LiveSessionController.allowsActiveTaskOpenMicSentence("hello", filterSideTalk: false))

        // Substantive multi-word corrections (>= 2 substantive words) still pass at active-task threshold (`0.52`).
        #expect(LiveSessionController.allowsActiveTaskOpenMicUtterance("actually make it about snow", probability: 0.52))
        #expect(LiveSessionController.allowsActiveTaskOpenMicUtterance("use Chrome instead", probability: 0.48))
        #expect(LiveSessionController.allowsActiveTaskOpenMicSentence("use Chrome instead", filterSideTalk: false))
    }
}
