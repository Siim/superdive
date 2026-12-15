import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct EarsTranscriptLogTests {
    let start = ContinuousClock.now

    @Test func keepsOnlyTheLastFiveMinutes() {
        var log = TranscriptLog()
        log.commit("first", at: start)
        log.commit("second", at: start + .seconds(200))
        log.commit("third", at: start + .seconds(290))
        #expect(log.text(now: start + .seconds(300)) == "[5m00s ago] first\n[1m40s ago] second\n[10s ago] third")
        #expect(log.text(now: start + .seconds(301)) == "[1m41s ago] second\n[11s ago] third")
        #expect(log.entries.map(\.text) == ["second", "third"])
        #expect(log.text(now: start + .seconds(600)) == nil)
        #expect(log.entries.isEmpty)
    }

    @Test func commitTrimsOldEntriesToo() {
        var log = TranscriptLog(window: .seconds(60))
        log.commit("old", at: start)
        log.commit("new", at: start + .seconds(61))
        #expect(log.entries.map(\.text) == ["new"])
    }

    @Test func partialIsShownLastAndClearedByCommit() {
        var log = TranscriptLog()
        log.update(partial: "  the weather  in ")
        #expect(log.text(now: start) == "[now] the weather in…")
        log.commit("The weather in Tallinn is cold.", at: start)
        #expect(log.partial == nil)
        log.update(partial: "")
        #expect(log.text(now: start + .seconds(5)) == "[5s ago] The weather in Tallinn is cold.")
    }

    @Test func blankCommitsAreDropped() {
        var log = TranscriptLog()
        log.commit("  \n ", at: start)
        #expect(log.entries.isEmpty)
        #expect(log.text(now: start) == nil)
    }

    @Test func textIsCappedToTheNewestCharacters() {
        var log = TranscriptLog(maxCharacters: 40)
        log.commit("aaaaaaaaaa", at: start)
        log.commit("bbbbbbbbbb", at: start + .seconds(1))
        log.commit("cccccccccc", at: start + .seconds(2))
        let text = log.text(now: start + .seconds(2))
        // 19 + 1 + 19 characters fit in 40; the oldest line does not.
        #expect(text == "[1s ago] bbbbbbbbbb\n[0s ago] cccccccccc")

        var tiny = TranscriptLog(maxCharacters: 8)
        tiny.commit("a long single segment", at: start)
        #expect(tiny.text(now: start) == " segment")
    }

    @Test func clearForgetsEverything() {
        var log = TranscriptLog()
        log.commit("x", at: start)
        log.update(partial: "y")
        log.clear()
        #expect(log.text(now: start) == nil)
    }
}
