import Foundation
import SuperdiveCore
import Testing

// The Talk shortcut's pure pieces, compiled in through the AppUIShared*.swift symlinks (Sources/Superdive/Logic).

@Suite struct ListenStateTests {
    /// A state with session 1 open and listening.
    func listening() -> ListenState {
        var state = ListenState()
        _ = state.open()
        _ = state.opened(1)
        return state
    }

    @Test func talkOpensOneSessionAtATime() {
        var state = ListenState()
        #expect(!state.micLive)
        let first = state.open()
        #expect(first == 1)
        #expect(state.micLive, "the mic opens before Scribe connects, so the indicator is on at once")
        let second = state.open()
        #expect(second == nil)
        let opened = state.opened(1)
        #expect(opened == .listen)
        #expect(state.phase == .live)
    }

    @Test func partialsAreShownButNeverRun() {
        var state = listening()
        let early = state.receive(.partial("open the"), from: 1)
        let later = state.receive(.partial(" open the calculator "), from: 1)
        #expect(early == nil && later == nil)
        #expect(state.partial == "open the calculator")
        #expect(state.micLive)
    }

    @Test func theFirstSentenceRunsAndClosesTheMic() {
        var state = listening()
        _ = state.receive(.partial("open calculator"), from: 1)
        let sentence = state.receive(.committed(" Open Calculator. "), from: 1)
        #expect(sentence == "Open Calculator.")
        #expect(!state.micLive)
        #expect(state.partial.isEmpty)
        let more = state.receive(.committed("and compute 12 times 7"), from: 1)
        #expect(more == nil, "one request per session")
        let ending = state.ended(1)
        #expect(ending == nil, "a session that gave its sentence ends quietly")
    }

    @Test func silenceEndsTheSessionAsTalkAgainWould() {
        var state = listening()
        let ends = state.idle(1)
        #expect(ends)
        #expect(state.phase == .finishing)
        #expect(state.micLive, "on until Ears has ended the session")
        let ending = state.ended(1)
        #expect(ending == .nothingHeard, "nothing heard is not a failure")
        #expect(!state.micLive)
        #expect(ListenState.idleTimeout == .seconds(10))
    }

    @Test func silenceLeavesWordsAndOtherSessionsAlone() {
        var state = listening()
        _ = state.receive(.partial("open the"), from: 1)
        let whileTalking = state.idle(1)
        #expect(!whileTalking, "words being said are Scribe's to commit")
        #expect(state.phase == .live)
        let unknown = state.idle(2)
        #expect(!unknown, "an older or unknown session")
        var connecting = ListenState()
        _ = connecting.open()
        let whileConnecting = connecting.idle(1)
        #expect(!whileConnecting, "not while Scribe is connecting")
        var finishing = listening()
        _ = finishing.finish()
        let whileFinishing = finishing.idle(1)
        #expect(!whileFinishing, "Talk again is already ending it")
        _ = state.drop()
        let afterStop = state.idle(1)
        #expect(!afterStop)
    }

    /// A state with session 1 open and the Talk key held down.
    func holding() -> ListenState {
        var state = ListenState()
        _ = state.open()
        state.hold()
        _ = state.opened(1)
        return state
    }

    /// "Open Notes … and make a new note called groceries", with a pause to think, the key down all the while.
    @Test func whileTalkIsHeldAPauseEndsNothing() {
        var state = holding()
        _ = state.receive(.partial("open notes"), from: 1)
        let first = state.receive(.committed("Open Notes."), from: 1)
        #expect(first == nil && state.micLive)
        #expect(state.partial == "Open Notes.", "what was heard stays in sight")
        let idle = state.idle(1)
        #expect(!idle)
        _ = state.receive(.partial("and make a new"), from: 1)
        #expect(state.partial == "Open Notes. and make a new")
        let flush = state.finish()
        #expect(flush)
        let request = state.take(.committed("And make a new note called groceries."), from: 1)
        #expect(request == .sentence("Open Notes. And make a new note called groceries.", explicit: true))
        #expect(!state.micLive && state.partial.isEmpty)
    }

    /// All of it was committed before the key came up: there is nothing more to wait for, or the mic just closes.
    @Test func lettingGoAfterAPauseSendsWhatWasKept() {
        // Scribe refuses a commit with less than 0.3 s of sound since its last one.
        for (emptyCommit, refusal) in [(true, nil), (false, nil), (false, .commitThrottled), (false, .insufficientAudioActivity)]
            as [(Bool, ScribeErrorKind?)] {
            var state = holding()
            _ = state.receive(.committed("Open Notes."), from: 1)
            _ = state.receive(.committed("Make a new note."), from: 1)
            _ = state.finish()
            if emptyCommit {
                let request = state.receive(.committed(""), from: 1)
                #expect(request == "Open Notes. Make a new note.")
                let ending = state.ended(1)
                #expect(ending == nil)
            } else {
                if let refusal { _ = state.receive(.error(refusal, ""), from: 1) }
                let ending = state.ended(1)
                #expect(ending == .heard("Open Notes. Make a new note.", explicit: true), "\(refusal?.rawValue ?? "no answer")")
            }
        }
        // Words that showed and were refused are missing.
        var cut = holding()
        _ = cut.receive(.committed("Delete the old drafts."), from: 1)
        _ = cut.receive(.partial("no"), from: 1)
        _ = cut.finish()
        _ = cut.receive(.error(.commitThrottled, ""), from: 1)
        guard case .unsent("Delete the old drafts. no", _)? = cut.ended(1) else { Issue.record("it ran or went"); return }
    }

    /// "Delete the old drafts … (the network goes) … but keep Anna's" must not run as either half.
    @Test func aHeldRequestWithAPieceMissingNeverRuns() {
        var state = holding()
        _ = state.receive(.committed("Delete the old drafts."), from: 1)
        _ = state.receive(.partial("but keep"), from: 1)
        _ = state.receive(.error(.connection, ""), from: 1)
        _ = state.receive(.partial(""), from: 1)
        _ = state.receive(.partial("please"), from: 1)
        _ = state.finish()
        let sent = state.receive(.committed("Please."), from: 1)
        #expect(sent == nil)
        guard case .unsent(let words, let problem)? = state.ended(1) else { Issue.record("it ran or went"); return }
        #expect(words == "Delete the old drafts. but keep Please." && problem.message.contains("Can't reach ElevenLabs"))

        // Its end showed, and no commit came for it.
        var cut = holding()
        _ = cut.receive(.committed("Delete the old drafts."), from: 1)
        _ = cut.receive(.partial("no don't"), from: 1)
        _ = cut.finish()
        let ending = cut.ended(1)
        #expect(ending == .unsent("Delete the old drafts. no don't", .cutOff))
        // The microphone went away under the key.
        var closed = holding()
        _ = closed.receive(.committed("Delete the old drafts."), from: 1)
        let early = closed.ended(1)
        #expect(early == .unsent("Delete the old drafts.", .cutOff))
    }

    /// Whatever took a part of it: the words of it that showed come back too, in their place, and with the reason.
    @Test func aRequestWithAMissingPartComesBackWhole() {
        let offline = VoiceProblem(.connection, detail: "")
        for (event, words, why) in [
            (.missed(.connection), "but keep", offline), (.missed(nil), "but keep", .cutOff),
            (.error(.connection, ""), "but keep", offline), (.echo("But keep Anna's."), "But keep Anna's.", .echo),
        ] as [(TranscriptEvent, String, VoiceProblem)] {
            var state = holding()
            _ = state.receive(.committed("Delete the old drafts."), from: 1)
            _ = state.receive(.partial("but keep"), from: 1)
            let goesOn = state.take(event, from: 1)
            #expect(goesOn == .nothing && state.micLive, "the key is still down")
            _ = state.receive(.partial("please"), from: 1)
            _ = state.finish()
            let sent = state.receive(.committed("Please."), from: 1)
            #expect(sent == nil)
            let ending = state.ended(1)
            #expect(ending == .unsent("Delete the old drafts. \(words) Please.", why))

            // After a tap it is over at once: nothing said later may run alone.
            var tapped = listening()
            _ = tapped.receive(.partial("but keep"), from: 1)
            let over = tapped.take(event, from: 1)
            #expect(over == .cut)
            _ = tapped.finish()
            let later = tapped.receive(.committed("Send it."), from: 1)
            #expect(later == nil)
            // And when it went before the key was up again after the tap.
            var quick = holding()
            _ = quick.take(.missed(nil), from: 1)
            let ends = quick.letGo()
            #expect(ends)
            _ = quick.finish()
            let nothing = quick.ended(1)
            #expect(nothing == .failed(.unheard), "nothing of it showed: that is said too")
        }
    }

    /// An error alone takes nothing: what was heard after it, or before, is all there.
    @Test func anErrorThatTookNothingSpoilsNothing() {
        for kind in [ScribeErrorKind.connection, .rateLimited, .transcriber] {
            var state = holding()
            _ = state.receive(.error(kind, ""), from: 1)
            _ = state.receive(.committed("Open Notes."), from: 1)
            _ = state.receive(.error(kind, ""), from: 1)
            _ = state.finish()
            let ending = state.ended(1)
            #expect(ending == .heard("Open Notes.", explicit: true))
        }
    }

    /// The microphone is closing, and Scribe answers what was said before the last pause first.
    @Test func aPartOfItIsNotTheRequest() {
        var state = holding()
        _ = state.receive(.partial("delete the old drafts"), from: 1)
        _ = state.finish()
        let first = state.take(.committedPart("Delete the old drafts."), from: 1)
        #expect(first == .nothing && state.partial == "Delete the old drafts.")
        let second = state.take(.committed("But keep Anna's."), from: 1)
        #expect(second == .sentence("Delete the old drafts. But keep Anna's.", explicit: true))
        // Dictated, each is typed as it comes.
        var dictation = ListenState()
        _ = dictation.open(staysOpen: true, asked: true)
        _ = dictation.opened(1)
        _ = dictation.finish()
        let typed = dictation.take(.committedPart("Hello Anna."), from: 1)
        #expect(typed == .sentence("Hello Anna.", explicit: true) && dictation.micLive)
        let last = dictation.take(.committed("Bye."), from: 1)
        #expect(last == .sentence("Bye.", explicit: true) && !dictation.micLive)
    }

    /// An answer to a review card that was cut off may have been a "no": the card doesn't go ahead by itself after it.
    @Test func whatWasNotHeardHoldsACardOnlyWithTalk() {
        #expect(VoiceRouting.holdsCard(after: .cutOff, mode: .pushToTalk))
        #expect(!VoiceRouting.holdsCard(after: nil, mode: .pushToTalk), "nothing was said")
        #expect(!VoiceRouting.holdsCard(after: .cutOff, mode: .openMic) && !VoiceRouting.holdsCard(after: .cutOff, mode: .wakePhrase))
    }

    @Test func theEndOfADictationSaysWhatWasKeptAndWhatIsMissing() {
        let moved = VoiceRouting.dictationMovedNotice, cut = VoiceRouting.dictationCutNotice
        let missed = VoiceRouting.dictationMissedNotice(VoiceProblem(.connection, detail: ""))
        #expect(VoiceRouting.dictationEndNotice(kept: nil, missed: nil) == nil)
        #expect(VoiceRouting.dictationEndNotice(kept: nil, missed: missed) == missed)
        #expect(VoiceRouting.dictationEndNotice(kept: moved, missed: nil) == moved)
        #expect(VoiceRouting.dictationEndNotice(kept: moved, missed: missed) == moved + " Some of what you said is missing.")
        #expect(VoiceRouting.dictationEndNotice(kept: cut, missed: missed) == cut, "it says so itself")
    }

    @Test func lostDictationIsHandedOverAndGoesOn() {
        func dictating() -> ListenState {
            var state = ListenState()
            _ = state.open(staysOpen: true, asked: true)
            _ = state.opened(1)
            _ = state.receive(.partial("see you on"), from: 1)
            return state
        }
        var state = dictating()
        let failed = state.take(.error(.connection, ""), from: 1)
        #expect(failed == .nothing && state.partial == "see you on", "they wait for what Ears says")
        let lost = state.take(.missed(.connection), from: 1)
        #expect(lost == .missed("see you on", VoiceProblem(.connection, detail: "")))
        #expect(state.partial.isEmpty && state.micLive)
        let next = state.take(.committed("On Friday."), from: 1)
        #expect(next == .sentence("On Friday.", explicit: false))
        // Showing for 20 seconds, or as the quota runs out: the words are the user's to have back.
        var idle = dictating()
        _ = idle.idle(1)
        let ending = idle.ended(1)
        #expect(ending == .unsent("see you on", .cutOff))
        var quota = dictating()
        _ = quota.receive(.error(.quotaExceeded, ""), from: 1)
        let used = quota.ended(1)
        #expect(used == .unsent("see you on", VoiceProblem(.quotaExceeded, detail: "")))
        // What the open mic hears is nobody's to have back.
        var openMic = ListenState()
        _ = openMic.open(staysOpen: true)
        _ = openMic.opened(1)
        _ = openMic.receive(.partial("in other news"), from: 1)
        let room = openMic.ended(1)
        #expect(room == .nothingHeard)
    }

    @Test func aTapLeavesTheEndToScribe() {
        var state = holding()
        let early = state.letGo()
        #expect(!early && !state.held)
        let request = state.receive(.committed("Open Safari."), from: 1)
        #expect(request == "Open Safari.")
        // Committed before the key was even up: that is the request.
        var quick = holding()
        _ = quick.receive(.committed("Stop."), from: 1)
        let sends = quick.letGo()
        #expect(sends)
    }

    @Test func stopForgetsWhatWasKeptAndTheOpenMicHasNoHold() {
        var state = holding()
        _ = state.receive(.committed("Delete everything."), from: 1)
        _ = state.drop()
        #expect(state.partial.isEmpty && !state.held)
        _ = state.open()
        let ending = state.ended(2)
        #expect(ending == .nothingHeard)
        var openMic = ListenState()
        _ = openMic.open(staysOpen: true)
        openMic.hold()
        _ = openMic.opened(1)
        let sentence = openMic.receive(.committed("Open Notes."), from: 1)
        #expect(sentence == "Open Notes.")
    }

    @Test func anEmptyCommitKeepsListening() {
        var state = listening()
        let silence = state.receive(.committed("  "), from: 1)
        #expect(silence == nil)
        #expect(state.micLive)
        let sentence = state.receive(.committed("scroll down"), from: 1)
        #expect(sentence == "scroll down")
    }

    @Test func stopDropsWhatWasSaid() {
        var state = listening()
        _ = state.receive(.partial("delete all my"), from: 1)
        let dropped = state.drop()
        #expect(dropped)
        #expect(!state.micLive)
        #expect(state.partial.isEmpty)
        let late = state.receive(.committed("delete all my files"), from: 1)
        #expect(late == nil, "a commit still in flight never runs")
        let ending = state.ended(1)
        #expect(ending == nil)
        let again = state.drop()
        #expect(!again)
    }

    @Test func anOlderSessionsEventsAreIgnored() {
        var state = ListenState()
        _ = state.open()
        _ = state.drop()
        let newer = state.open()
        #expect(newer == 2)
        let staleOpen = state.opened(1)
        let staleSentence = state.receive(.committed("open Safari"), from: 1)
        let staleEnding = state.ended(1, error: SuperdiveError.scribe("Can't reach ElevenLabs."))
        #expect(staleOpen == .close)
        #expect(staleSentence == nil)
        #expect(staleEnding == nil)
        #expect(state.micLive, "the newer session is untouched")
        let opened = state.opened(2)
        let sentence = state.receive(.committed("open Mail"), from: 2)
        #expect(opened == .listen)
        #expect(sentence == "open Mail")
    }

    @Test func talkAgainCommitsWhatIsInFlight() {
        var state = listening()
        _ = state.receive(.partial("open calc"), from: 1)
        let flushNow = state.finish()
        #expect(flushNow)
        #expect(state.phase == .finishing)
        #expect(state.micLive, "on until the last words are in")
        let again = state.finish()
        #expect(!again, "a second press changes nothing")
        let sentence = state.receive(.committed("open Calculator"), from: 1)
        #expect(sentence == "open Calculator")
    }

    @Test func talkAgainWithNothingCommittedEndsQuietly() {
        var state = listening()
        _ = state.finish()
        let ending = state.ended(1)
        #expect(ending == .nothingHeard)
        #expect(!state.micLive)
    }

    @Test func talkAgainWhileConnectingFlushesOnceOpen() {
        var state = ListenState()
        _ = state.open()
        let flushNow = state.finish()
        #expect(!flushNow, "nothing to flush before Ears listens")
        let opened = state.opened(1)
        #expect(opened == .finish)
        let sentence = state.receive(.committed("open Notes"), from: 1)
        #expect(sentence == "open Notes", "words buffered while connecting still run")
    }

    @Test func stopWhileConnectingClosesWhatOpens() {
        var state = ListenState()
        _ = state.open()
        _ = state.drop()
        let opened = state.opened(1)
        let ending = state.ended(1, error: CancellationError())
        #expect(opened == .close)
        #expect(ending == nil)
    }

    @Test func failuresSayWhyAndWhereToFixThem() {
        var state = ListenState()
        _ = state.open()
        let noMic = state.ended(1, error: SuperdiveError.permission("Microphone"))
        #expect(noMic == .failed(VoiceProblem(message: "Superdive needs the Microphone to hear you. Allow it in Setup.",
                                               needsSetup: true)))

        _ = state.open()
        _ = state.opened(2)
        _ = state.receive(.error(.auth, "invalid api key"), from: 2)
        let rejected = state.ended(2)
        #expect(rejected == .failed(.rejectedKey))

        _ = state.open()
        _ = state.opened(3)
        _ = state.receive(.error(.quotaExceeded, ""), from: 3)
        _ = state.receive(.warning("keyterms rejected"), from: 3)
        let quota = state.ended(3)
        #expect(quota == .failed(VoiceProblem(message: "Your ElevenLabs quota is used up.", needsSetup: false)))
    }

    @Test func silenceIsNotAFailure() {
        var state = listening()
        _ = state.receive(.error(.insufficientAudioActivity, ""), from: 1)
        let quiet = state.ended(1)
        #expect(quiet == .nothingHeard)

        _ = state.open()
        let cancelled = state.ended(2, error: CancellationError())
        #expect(cancelled == .nothingHeard)
    }

    @Test func aSentenceAfterAnErrorStillRuns() {
        var state = listening()
        _ = state.receive(.error(.transcriber, "hiccup"), from: 1)
        let sentence = state.receive(.committed("open Music"), from: 1)
        let ending = state.ended(1)
        #expect(sentence == "open Music")
        #expect(ending == nil)
    }

    @Test func voiceProblemsFromWhatEarsThrows() {
        #expect(VoiceProblem(SuperdiveError.missingKey("ElevenLabs")) == .missingKey)
        #expect(VoiceProblem.missingKey.needsSetup)
        #expect(VoiceProblem(SuperdiveError.permission("Screen Recording"))
            == VoiceProblem(message: "Superdive needs Screen Recording to hear the computer. Allow it in Setup.", needsSetup: true))
        #expect(VoiceProblem(ScribeErrorKind.auth.userError()) == .rejectedKey)
        #expect(VoiceProblem(SuperdiveError.scribe("Can't reach ElevenLabs. Check your internet connection."))
            == VoiceProblem(message: "Can't reach ElevenLabs. Check your internet connection.", needsSetup: false))
        #expect(VoiceProblem(SuperdiveError.refused("No microphone is connected.")).message == "No microphone is connected.")
    }
}

@Suite struct SpeculationTimerTests {
    let start = ContinuousClock.now
    func at(_ milliseconds: Int) -> ContinuousClock.Instant { start + .milliseconds(milliseconds) }

    @Test func aPartialThatHoldsStillFor160msIsPlannedAhead() {
        var timer = SpeculationTimer()
        #expect(SpeculationTimer.window == .milliseconds(160))
        timer.heard("email Anna that I'm late", at: at(0))
        #expect(timer.deadline == at(160))
        let early = timer.fire(at: at(159), busy: false)
        let due = timer.fire(at: at(160), busy: false)
        #expect(early == nil)
        #expect(due == "email Anna that I'm late")
        #expect(timer.deadline == nil)
        let again = timer.fire(at: at(600), busy: false)
        #expect(again == nil, "handed out once")
    }

    @Test func theSameWordsAgainKeepTheirDeadline() {
        var timer = SpeculationTimer()
        timer.heard("email Anna that", at: at(0))
        timer.heard(" email Anna that ", at: at(100))
        #expect(timer.deadline == at(160))
        let due = timer.fire(at: at(160), busy: false)
        #expect(due == "email Anna that")
    }

    @Test func newWordsRestartTheWait() {
        var timer = SpeculationTimer()
        timer.heard("email Anna that", at: at(0))
        timer.heard("email Anna that I'm", at: at(100))
        let early = timer.fire(at: at(160), busy: false)
        let due = timer.fire(at: at(260), busy: false)
        #expect(early == nil)
        #expect(due == "email Anna that I'm")
    }

    @Test func incompletePartialsAreNotPlannedWhileOpenAppClickAndFastCommandsAre() {
        var timer = SpeculationTimer()
        timer.heard("hello world", at: at(0))
        #expect(timer.deadline == nil)
        timer.heard("open the", at: at(50))
        #expect(timer.deadline == nil, "incomplete open phrase waits for an app name")
        timer.heard("click Send", at: at(75))
        #expect(timer.deadline == nil, "risky 2-word click never speculates")
        timer.heard("open Mail", at: at(100))
        #expect(timer.deadline == at(260), "2-word app-opening prefix is eligible for side-effect-free speculation")
        timer.heard("scroll down", at: at(120))
        #expect(timer.deadline == at(280), "complete fast command warms addressee check on steady partial")
        timer.heard("", at: at(200))
        #expect(timer.deadline == nil, "an emptied partial drops the pending one")
        let due = timer.fire(at: at(1000), busy: false)
        #expect(due == nil)
    }

    @Test func lockedPrefixFiresImmediatelyMidSentenceOncePerClause() {
        var timer = SpeculationTimer()
        // Fluent continuous speech never pauses for 160 ms, yet crossing "and" locks "open Safari" with 0 ms wait.
        timer.heard("open Safari", at: at(0))
        #expect(timer.deadline == at(160))
        timer.heard("open Safari and", at: at(80))
        #expect(timer.deadline == at(80), "word-locked prefix fires immediately with 0 ms wait")
        let immediate = timer.fire(at: at(80), busy: false)
        #expect(immediate == "open Safari")

        // Continuing past the locked prefix falls back to the normal 160 ms steady window (fires locked clause once).
        timer.heard("open Safari and search Swift", at: at(140))
        #expect(timer.deadline == at(300))
        let full = timer.fire(at: at(300), busy: false)
        #expect(full == "open Safari and search Swift")

        // Contradiction clears prepared + locked state so a replacement locked prefix fires immediately too.
        let contradicted = timer.heard("switch to Mail then reply", at: at(350))
        #expect(contradicted)
        #expect(timer.deadline == at(350))
        #expect(timer.fire(at: at(350), busy: false) == "switch to Mail")

        // Works for safe clicks and Estonian open verbs as well.
        var clickTimer = SpeculationTimer()
        clickTimer.heard("click Compose and write an email", at: at(0))
        #expect(clickTimer.deadline == at(0))
        #expect(clickTimer.fire(at: at(0), busy: false) == "click Compose")

        var etTimer = SpeculationTimer()
        etTimer.heard("ava Mail ja kirjuta Siimule", at: at(0))
        #expect(etTimer.deadline == at(0))
        #expect(etTimer.fire(at: at(0), busy: false) == "ava Mail")

        // Retractions and risky clicks never early-fire.
        var safeTimer = SpeculationTimer()
        safeTimer.heard("click Send and close the window", at: at(0))
        #expect(safeTimer.deadline == at(160))
        safeTimer.heard("open Safari, actually open Notes", at: at(50))
        #expect(safeTimer.deadline == at(210))
    }

    @Test func extendingPrefixKeepsPreparedSpeculationWhileContradictionFlagsDrop() {
        var timer = SpeculationTimer()
        let firstHeard = timer.heard("open Numbers", at: at(0))
        #expect(!firstHeard)
        let firstFired = timer.fire(at: at(160), busy: false)
        #expect(firstFired == "open Numbers")

        // Extending the prefix does not contradict what already ran, and schedules the longer partial.
        let extended = timer.heard("open Numbers and make a table", at: at(400))
        #expect(!extended)
        #expect(timer.deadline == at(560))

        // Diverging or retracting flags contradiction immediately so callers drop speculation before commit.
        let diverged = timer.heard("open Notes instead", at: at(500))
        #expect(diverged)
        let secondFired = timer.fire(at: at(660), busy: false)
        #expect(secondFired == "open Notes instead")
        let retracted = timer.heard("open Notes, actually never mind", at: at(800))
        #expect(retracted)
    }

    @Test func nothingIsPlannedWhileATaskRuns() {
        var timer = SpeculationTimer()
        timer.heard("make it say twenty minutes", at: at(0))
        let busy = timer.fire(at: at(200), busy: true)
        #expect(busy == nil)
        #expect(timer.pending == nil)
        timer.heard("make it say twenty minutes", at: at(400))
        let due = timer.fire(at: at(560), busy: false)
        #expect(due == "make it say twenty minutes", "words skipped while busy don't count as prepared")
    }

    @Test func commitStopAndTalkAgainCancelThePendingOne() {
        var timer = SpeculationTimer()
        timer.heard("open the downloads folder", at: at(0))
        timer.cancel()
        #expect(timer.deadline == nil)
        let due = timer.fire(at: at(200), busy: false)
        #expect(due == nil)
    }

    @Test func wordsAlreadyPreparedAreNotPreparedAgain() {
        var timer = SpeculationTimer()
        timer.heard("open the downloads folder", at: at(0))
        let first = timer.fire(at: at(160), busy: false)
        #expect(first == "open the downloads folder")
        timer.heard("open the downloads folder", at: at(300))
        #expect(timer.deadline == nil)

        // Different words replace the Pilot's plan, so going back to the first words plans them again.
        timer.heard("open the documents folder", at: at(400))
        let second = timer.fire(at: at(560), busy: false)
        timer.heard("open the downloads folder", at: at(700))
        let third = timer.fire(at: at(860), busy: false)
        #expect(second == "open the documents folder")
        #expect(third == "open the downloads folder")
    }

    @Test func aNewSessionForgetsWhatWasPrepared() {
        var timer = SpeculationTimer()
        timer.heard("open the downloads folder", at: at(0))
        _ = timer.fire(at: at(160), busy: false)
        timer.reset()
        timer.heard("open the downloads folder", at: at(5000))
        let due = timer.fire(at: at(5160), busy: false)
        #expect(due == "open the downloads folder")
    }
}

@Suite struct AudioFileOptionTests {
    @Test func audioFileIsAPath() {
        #expect(LaunchOptions(arguments: ["x", "--audio-file", "/tmp/cmd.aiff"]).audioFile == URL(fileURLWithPath: "/tmp/cmd.aiff"))
        #expect(LaunchOptions(arguments: ["x", "--audio-file", "~/cmd.aiff"]).audioFile?.path
            == FileManager.default.homeDirectoryForCurrentUser.appending(path: "cmd.aiff").path)
        #expect(LaunchOptions(arguments: ["x", "--audio-file"]).audioFile == nil)
        #expect(LaunchOptions(arguments: ["x"]).audioFile == nil)
    }
}
