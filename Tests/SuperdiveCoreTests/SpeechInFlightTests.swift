import Foundation
import Testing
@testable import SuperdiveCore

/// What was said, and what of it has a text.
@Suite struct SpeechInFlightTests {
    private let start = ContinuousClock.now
    private let patience: Duration = .seconds(1.5)
    private func at(_ seconds: Double) -> ContinuousClock.Instant { start + .seconds(seconds) }

    /// Speech from `began` to `ended` (nil while it goes on), with `shown` showing as it began.
    private func said(_ stretches: [(began: Double, ended: Double?, shown: String)]) -> SpeechInFlight {
        var speech = SpeechInFlight()
        for stretch in stretches {
            speech.speechStarted(at: at(stretch.began), shown: stretch.shown)
            if let ended = stretch.ended { speech.speechStopped(at: at(ended)) }
        }
        return speech
    }

    @Test func aTextAnswersTheSpeechThatHadEnded() {
        var speech = said([(0, 1, ""), (1.4, 2, "open notes")])
        #expect(!speech.isEmpty && speech.began == at(0))
        speech.answered(with: "Open Notes and make a note.", silence: .seconds(1.5), patience: patience, at: at(3))
        #expect(speech.isEmpty && speech.began == nil)
        // Silence, however long, is nothing to answer.
        speech.speechStopped(at: at(9))
        #expect(speech.isEmpty)
    }

    /// Scribe's text for what came before the pause arrives while the user has gone on.
    @Test func speechStillGoingOnIsNotInAText() {
        var speech = said([(0, 1, ""), (2.9, nil, "delete the old drafts")])
        speech.answered(with: "Delete the old drafts.", silence: .seconds(1.5), patience: patience, at: at(3.2))
        #expect(!speech.isEmpty && speech.began == at(2.9))
        speech.speechStopped(at: at(4))
        speech.commitSent(at: at(4.1))
        speech.answered(with: "But keep Anna's.", silence: .seconds(1.5), patience: patience, at: at(4.3))
        #expect(speech.isEmpty)
    }

    /// Superdive's own commit is about what was said before it, even if its answer takes so long that more has been said.
    @Test func theAnswerToACommitIsAboutWhatCameBeforeIt() {
        var speech = said([(0, 1, "")])
        speech.commitSent(at: at(1.36))
        speech.speechStarted(at: at(1.5), shown: "hello anna")
        speech.speechStopped(at: at(1.8))
        speech.commitSent(at: at(2.1))
        speech.answered(with: "Hello Anna.", silence: .seconds(1.15), patience: patience, at: at(2.3))
        #expect(speech.began == at(1.5), "said after that commit")
        speech.answered(with: "Bye.", silence: .seconds(1.15), patience: patience, at: at(2.5))
        #expect(speech.isEmpty)
        // Cut off by the microphone closing, with no end of its own.
        var open = said([(0, nil, "")])
        open.commitSent(at: at(2))
        open.answered(with: "Open Notes.", silence: .seconds(1.5), patience: patience, at: at(2.2))
        #expect(open.isEmpty)
    }

    /// On a slow connection the text of the turn Scribe ended at a pause comes after all is said, and after the commit sent
    /// as the key came up: it has only the words from before the pause.
    @Test func theTextOfAnEarlierTurnLeavesTheRestUnanswered() {
        func answers(pause: Double, text: String, shown: String = "delete the old drafts") -> SpeechInFlight {
            var speech = said([(0, 1, ""), (1 + pause, 2 + pause, shown)])
            speech.commitSent(at: at(2.1 + pause))
            speech.answered(with: text, silence: .seconds(1.5), patience: patience, at: at(2.15 + pause))
            return speech
        }
        var speech = answers(pause: 1.8, text: "Delete the old drafts.")
        #expect(speech.began == at(2.8))
        speech.answered(with: "But keep Anna's.", silence: .seconds(1.5), patience: patience, at: at(4.3))
        #expect(speech.isEmpty, "the commit is answered now")
        #expect(answers(pause: 1.8, text: "Delete the old drafts but keep Anna's.").isEmpty, "Scribe took it for one turn")
        #expect(answers(pause: 0.6, text: "Delete the old drafts.").isEmpty, "no pause ended a turn: the rest was a noise")
        #expect(answers(pause: 1.8, text: "", shown: "").isEmpty, "no words in either")
        #expect(answers(pause: 1.8, text: "Open Notes.", shown: "").isEmpty, "a cough before the request")
    }

    /// The final text isn't spelled as what showed, in any language: that doesn't make it the whole request.
    @Test func aTextWithNothingNewInItIsOfTheEarlierTurn() {
        func began(shown: String, text: String) -> ContinuousClock.Instant? {
            var speech = said([(0, 1, ""), (2.8, 3.8, shown)])
            speech.commitSent(at: at(3.9))
            speech.answered(with: text, silence: .seconds(1.5), patience: patience, at: at(3.95))
            return speech.began
        }
        for (shown, text) in [("delete the old draft", "Delete the old drafts."), ("kustuta vanad mustandit", "Kustuta vanad mustandid."),
                              ("move it to half past five", "Move it to 5:30."), ("call her at 10 am", "Call her at 10 a.m."),
                              ("lükka kell viis", "Lükka kell 5.")] {
            #expect(began(shown: shown, text: text) == at(2.8), "\(text)")
        }
        for (shown, text) in [("delete the old drafts", "Delete the old drafts. No."), ("kustuta mustandid", "Kustuta mustandid. Ei."), ("", "Yes.")] {
            #expect(began(shown: shown, text: text) == nil, "\(text)")
        }
    }

    /// The commit sent in the pause was for the same words, so it is answered with them. One sent after Scribe had ended the
    /// turn by itself found nothing, and says so later: that isn't the answer to the last one.
    @Test func theCommitsOfAnEarlierTurnGoWithIt() {
        for (committed, isAnswered) in [(1.4, true), (3, false)] {
            var speech = said([(0, 1, "")])
            speech.commitSent(at: at(committed))
            speech.speechStarted(at: at(3.2), shown: "delete the old drafts")
            speech.speechStopped(at: at(3.6))
            speech.commitSent(at: at(3.7))
            speech.answered(with: "Delete the old drafts.", silence: .seconds(1.5), patience: patience, at: at(3.8))
            #expect(speech.began == at(3.2))
            if !isAnswered { speech.answered(with: "", silence: .seconds(1.5), patience: patience, at: at(3.9)) }
            #expect(speech.began == at(3.2))
            speech.answered(with: "But keep Anna's.", silence: .seconds(1.5), patience: patience, at: at(4))
            #expect(speech.isEmpty, "sent at \(committed)")
        }
    }

    /// Background sound can keep Scribe from ending a turn at a pause. Then the one text is the answer to the commit, although a
    /// noise came after the pause: when nothing more comes, nothing is missing.
    @Test func whenNoMoreComesTheTextWasTheAnswer() {
        func answered(at time: Double, commits: Bool = true) -> SpeechInFlight {
            var speech = said([(0, 1, ""), (3, 3.2, "open notes")])
            if commits { speech.commitSent(at: at(3.3)) }
            speech.answered(with: "Open Notes.", silence: .seconds(1.5), patience: patience, at: at(time))
            return speech
        }
        var speech = answered(at: 3.5)
        #expect(!speech.isEmpty, "it may be the turn before the pause, late")
        speech.waited()
        #expect(speech.isEmpty)
        #expect(answered(at: 4.5).isEmpty, "too late to be that")
        // Refused: that text was Scribe's own, and the commit had something else to answer.
        speech = answered(at: 3.5)
        speech.refused()
        speech.waited()
        #expect(!speech.isEmpty)
        // Nothing was asked for yet, or something was after it: no answer to that is no answer.
        speech = answered(at: 3.5, commits: false)
        speech.waited()
        #expect(!speech.isEmpty)
        speech.commitSent(at: at(3.6))
        speech.waited()
        #expect(!speech.isEmpty)
    }

    /// Scribe is sure of the end while the gate still waits out the last word.
    @Test func aTextBeforeTheGateSaysTheyStoppedLeavesOnlyWhatIsSaidAfterIt() {
        var speech = said([(0, nil, "")])
        speech.answered(with: "Open Notes.", silence: .seconds(1.5), patience: patience, at: at(1.2))
        speech.speechStopped(at: at(1))
        #expect(speech.isEmpty, "they had stopped before it came")
        // They hadn't: the rest is still due, and begins where the text left off.
        speech = said([(0, nil, "")])
        speech.answered(with: "Delete the old drafts.", silence: .seconds(1.5), patience: patience, at: at(1.2))
        #expect(speech.began == at(1.2))
        speech.speechStopped(at: at(2))
        #expect(!speech.isEmpty)
        speech.commitSent(at: at(2.1))
        speech.answered(with: "But keep Anna's.", silence: .seconds(1.5), patience: patience, at: at(2.3))
        #expect(speech.isEmpty)
        // The key came up at once, and Scribe had too little sound for another commit.
        speech = said([(0, nil, "")])
        speech.answered(with: "Open Notes.", silence: .seconds(1.5), patience: patience, at: at(1.2))
        speech.commitSent(at: at(1.3))
        speech.refused()
        #expect(speech.isEmpty)
        // Something said only after the text is still missing then, and so is what no text has the beginning of.
        speech = said([(0, 1, "")])
        speech.answered(with: "Open Notes.", silence: .seconds(1.5), patience: patience, at: at(1.2))
        speech.speechStarted(at: at(1.25), shown: "")
        speech.commitSent(at: at(1.4))
        speech.refused()
        #expect(speech.began == at(1.25))
        speech = said([(0, nil, "")])
        speech.answered(with: "", silence: .seconds(1.5), patience: patience, at: at(0.5))
        speech.refused()
        #expect(speech.began == at(0))
    }

    @Test func whatIsLostOrDroppedIsNotWaitedFor() {
        var speech = said([(0, 1, ""), (2, nil, "")])
        speech.commitSent(at: at(3))
        speech.forget()
        #expect(speech.isEmpty && speech == SpeechInFlight())
        // The stretch that was going on ends: nothing new.
        speech.speechStopped(at: at(4))
        #expect(speech.isEmpty)
        // On the next connection no commit is on its way.
        var again = said([(0, 1, "")])
        again.commitSent(at: at(-1))
        again.startsOver()
        again.answered(with: "Open Notes.", silence: .seconds(1.5), patience: patience, at: at(2))
        #expect(again.isEmpty)
    }

    @Test func anHourOfNoiseIsNotKept() {
        var speech = SpeechInFlight()
        for index in 0..<10_000 {
            speech.speechStarted(at: at(Double(index)), shown: "")
            speech.speechStopped(at: at(Double(index) + 0.5))
        }
        #expect(speech.began == at(9_936))
    }
}
