import Foundation
import Testing
@testable import SuperdiveCore

/// What was said, and what of it has a text.
@Suite struct SpeechInFlightTests {
    private let start = ContinuousClock.now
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
        speech.answered(with: "Open Notes and make a note.", silence: .seconds(1.5))
        #expect(speech.isEmpty && speech.began == nil)
        // Silence, however long, is nothing to answer.
        speech.speechStopped(at: at(9))
        #expect(speech.isEmpty)
    }

    /// Scribe's text for what came before the pause arrives while the user has gone on.
    @Test func speechStillGoingOnIsNotInAText() {
        var speech = said([(0, 1, ""), (2.9, nil, "delete the old drafts")])
        speech.answered(with: "Delete the old drafts.", silence: .seconds(1.5))
        #expect(!speech.isEmpty && speech.began == at(2.9))
        speech.speechStopped(at: at(4))
        speech.commitSent(at: at(4.1))
        speech.answered(with: "But keep Anna's.", silence: .seconds(1.5))
        #expect(speech.isEmpty)
    }

    /// Superdive's own commit is about what was said before it, even if its answer takes so long that more has been said.
    @Test func theAnswerToACommitIsAboutWhatCameBeforeIt() {
        var speech = said([(0, 1, "")])
        speech.commitSent(at: at(1.36))
        speech.speechStarted(at: at(1.5), shown: "hello anna")
        speech.speechStopped(at: at(1.8))
        speech.commitSent(at: at(2.1))
        speech.answered(with: "Hello Anna.", silence: .seconds(1.15))
        #expect(speech.began == at(1.5), "said after that commit")
        speech.answered(with: "Bye.", silence: .seconds(1.15))
        #expect(speech.isEmpty)
        // Cut off by the microphone closing, with no end of its own.
        var open = said([(0, nil, "")])
        open.commitSent(at: at(2))
        open.answered(with: "Open Notes.", silence: .seconds(1.5))
        #expect(open.isEmpty)
    }

    /// On a slow connection the text of the turn Scribe ended at a pause comes after all is said, and after the commit sent
    /// as the key came up: it has only the words from before the pause.
    @Test func theTextOfAnEarlierTurnLeavesTheRestUnanswered() {
        func answers(pause: Double, text: String, shown: String = "delete the old drafts") -> SpeechInFlight {
            var speech = said([(0, 1, ""), (1 + pause, 2 + pause, shown)])
            speech.commitSent(at: at(2.1 + pause))
            speech.answered(with: text, silence: .seconds(1.5))
            return speech
        }
        var speech = answers(pause: 1.8, text: "Delete the old drafts.")
        #expect(speech.began == at(2.8))
        speech.answered(with: "But keep Anna's.", silence: .seconds(1.5))
        #expect(speech.isEmpty, "the commit is answered now")
        #expect(answers(pause: 1.8, text: "Delete the old drafts but keep Anna's.").isEmpty, "Scribe took it for one turn")
        #expect(answers(pause: 0.6, text: "Delete the old drafts.").isEmpty, "no pause ended a turn: the rest was a noise")
        #expect(answers(pause: 1.8, text: "", shown: "").isEmpty, "no words in either")
        #expect(answers(pause: 1.8, text: "Open Notes.", shown: "").isEmpty, "a cough before the request")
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
        again.answered(with: "Open Notes.", silence: .seconds(1.5))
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
