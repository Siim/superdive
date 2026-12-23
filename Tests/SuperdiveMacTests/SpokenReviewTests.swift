import Foundation
import Testing
import SuperdiveCore

// What a sentence is to a review card (`SpokenReview`): the words that go ahead are few and exact, a no in any form
// works, and everything around them does neither. Compiled in through AppUISharedSpokenReview.swift.

private let shown = ContinuousClock.now
private let verbs: [SpokenReview.Verb] = [.send, .post, .submit, .delete, .bringForward, .click, .press, .type, .open, .drag, .other]

private func card(_ verb: SpokenReview.Verb = .send, hand: ReviewHand? = nil) -> SpokenReview {
    SpokenReview(request: 3, verb: verb, hand: hand, shownAt: shown)
}

/// Heard as an answer should be: begun two seconds after the card came up, with nothing just before it.
private func hearing(_ mode: VoiceMode = .openMic, began: Duration? = .seconds(2), alone: Bool = true) -> SpokenReview.Hearing {
    SpokenReview.Hearing(mode: mode, said: .init(began: began.map { shown + $0 }, alone: alone))
}

@Suite struct SpokenReviewTests {
    /// Every sentence that goes ahead, by card. Nothing else may.
    static let approvals: [(SpokenReview.Verb, [String])] = [
        (.send, ["Send it", "Send it.", "send it!", "SEND IT", " Send it. ", "Send.", "Send email.", "Send the email.",
                 "Send message.", "Send the message.", "Approve", "Approve.", "approve!",
                 "Saada ära.", "saada ära", "Saada.", "Saada see ära.", "Saada kiri.", "Saada kiri ära.", "Saada sõnum.",
                 "Saada sõnum ära.", "Kinnita.", "Kiida heaks.",
                 "Superdive, send it.", "Hey Superdive, send it.", "Superdive, approve.", "Superdive, saada ära."]),
        (.post, ["Post it.", "Post.", "Approve.", "Postita.", "Postita see.", "Kinnita."]),
        (.submit, ["Submit it.", "Submit.", "Approve.", "Esita.", "Esita see.", "Kinnita."]),
        (.delete, ["Delete it.", "Delete.", "Approve.", "Kustuta.", "Kustuta ära.", "Kustuta see.", "Kustuta see ära.", "Kinnita."]),
        (.bringForward, ["Bring it forward.", "Bring forward.", "Approve.", "Too ette.", "Too see ette.", "Kinnita."]),
        (.click, ["Click it.", "Approve.", "Kinnita."]),
        (.press, ["Press it.", "Approve.", "Kinnita."]),
        (.type, ["Type it.", "Approve.", "Kinnita."]),
        (.open, ["Open it.", "Approve.", "Kinnita."]),
        (.drag, ["Drag it.", "Approve.", "Kinnita."]),
        (.other, ["Approve.", "Kinnita."]),
    ]

    static let refusals = [
        "No", "No.", "No!", "no no", "No, no, no.", "Nope.", "Nah.", "No, thanks.", "No thank you.", "No way.", "Okay, no.",
        "Oh no.", "Please, no.", "Um, no.", "(laughs) No.", "Absolutely not.",
        "Cancel", "Cancel.", "Cancel it.", "Cancel that.", "Cancel this, please.", "No, cancel.", "No, cancel it.",
        "Decline.", "Decline it.", "Reject.", "Reject it.",
        "Don't.", "Don\u{2019}t.", "Please don't.", "Don't do it.", "Don't do that.", "Do not.",
        "Don't send it.", "Don\u{2019}t send it.", "Don't send it yet.", "Do not send it.", "Do not send that.", "Don't send the email.",
        "Please don't send it.", "No, don't send it.", "No, no, don't send it yet.", "Never send it.", "Don't send.",
        "Not now.", "Not yet.", "No, not now.", "No, not yet, thanks.", "Leave it.", "Skip it.",
        "Don't delete it.", "Don't post it.", "Don't pay.", "Don't approve it.", "Don't bring it forward.",
        "Superdive, no.", "Superdive, cancel.", "Superdive, don't send it.",
        "Ei", "Ei.", "Ei, ei.", "Ei, aitäh.", "Ei taha.", "Ei saada.", "Ei ole vaja.", "Pole vaja.", "Mitte praegu.",
        "Mitte veel.", "Mitte nüüd.", "Ei, mitte praegu.", "Ära saada nüüd.", "Ära saada.", "Ära saada veel.", "Ära saada seda.", "Ära saada seda kirja.",
        "Palun ära saada.", "Ei, ära saada.", "Ära tee.", "Ära tee seda.", "Ära kustuta.", "Ära kustuta seda.", "Ära maksa.",
        "Tühista.", "Tühista see.", "Ei, tühista.", "Keeldu.", "Loobu.", "Jäta ära.", "Jäta vahele.", "Ärge saatke." ,
        "Superdive, ei.",
    ]

    /// Neither a yes nor, by itself, an answer: none of these may go ahead on any card.
    static let neverApprove = [
        // A yes that people say all day.
        "Yes.", "Yes", "Yeah.", "Yep.", "Yup.", "Ok.", "OK", "Okay.", "Sure.", "Right.", "Fine.", "Good.", "Great.", "Perfect.",
        "Uh-huh.", "Mm-hmm.", "Go ahead.", "Go on.", "Go for it.", "Do it.", "Yes, do it.", "Continue.", "Proceed.", "Resume.",
        "Sounds good.", "Looks good.", "Confirm.", "Accept.", "Allow it.", "Thanks.", "Thank you.",
        "Jah.", "Jaa.", "Okei.", "Olgu.", "Hästi.", "Selge.", "Sobib.", "Tee ära.", "Tee seda.", "Jätka.", "Luba.", "Aitäh.",
        "Mine edasi.", "Nõus.", "Väga hea.",
        // The words, asked.
        "Send it?", "Send?", "Approve?", "Superdive, send it?", "Should I send it?", "Did you send it?", "Can you send it?",
        "Shall we send it?", "Send it, right?", "Do you approve?", "Why send it?", "Who approved it?", "Is it safe to send it?",
        "Saada?", "Saada ära?", "Kas saadan ära?", "Kas saata?", "Kinnita?", "Kas sa kustuta ära?", "Kustuta?",
        // The words with more around them.
        "Yes, send it.", "Send it, please.", "Please send it.", "Send it now.", "Just send it.", "OK, send it.", "Send it to Anna.",
        "Send it to everyone.", "Send it tomorrow.", "Send it later.", "Send it at five.", "Send it again.", "Send it back.",
        "Send it without the attachment.", "Send it but change the subject.", "Send it and close the window.", "Send it instead.",
        "Then send it.", "I'll send it.", "I will send it.", "Let me send it.", "Let's send it.", "We should send it.",
        "He said send it.", "She told me to approve.", "I approve.", "I approve of that.", "I don't approve.", "Approve it.",
        "Approved.", "Approve that one.", "Approve everything.", "Approve all.", "Always approve.", "Send them.", "Send that.",
        "Send this.", "Send her.", "Send him the file.", "Send it off.", "Resend it.", "Send the other one.", "Send everything.",
        "If it looks right, send it.", "Once it's fixed, send it.", "Before you send it, read it.", "Read it, then send it.",
        "First check it, then send it.", "Wait, send it.", "Stop, send it.", "Hold on, send it.", "No, send it.",
        "No, send it to Bob.", "Not that one, send it.", "I wouldn't send it.", "You can't send it.", "Nobody approve.",
        "Jah, saada ära.", "Palun saada ära.", "Saada ära palun.", "Saada ära homme.", "Saada Annale.", "Saada see Annale.",
        "Saada hiljem.", "Ma saadan ise ära.", "Ta ütles, et saada ära.", "Saada uuesti.", "Ei, saada Annale.",
        "Oota, saada ära.", "Kõigepealt muuda pealkirja.", "Kinnita see.", "Ma kinnitan.", "Muuda ja saada ära.",
        // "Saada ära" goes ahead; "saada, ära" is "send, don't".
        "Saada, ära.", "Saada. Ära!", "Kustuta, ära.", "Send. It.", "Send, it.",
        // Trailing off, or cut.
        "Send it…", "Send it...", "Send it,", "Send it -", "Send it, and", "Approve…", "Saada ära…", "Send it:",
        // A sound tag with it: someone laughed, or the mic isn't sure.
        "(laughs) Send it.", "[music] Approve.",
        // Requests and corrections.
        "Open Notes.", "Scroll down.", "Go back.", "Close the window.", "Change the subject first.", "Add Bob to it.",
        "What does it say?", "Read it to me.", "Who is it to?", "Make it shorter.", "Remember that I like tea.",
        "Turn off voice replies.", "What are my agents doing?", "Tell the agent to approve it.", "Send it to the agent.",
        "Click Send.", "Press Send.", "Click the Send button.", "Hit send.", "Vajuta saada.", "Ava Märkmed.",
        // Homophones and neighbours.
        "Sent it.", "Sand it.", "Send in.", "Sendit.", "Spend it.", "A proof.", "Improve.", "Approval.", "Saadan.", "Saatsin ära.",
        "Kinnitus.", "Superdive.", "", ".", "…", "?",
    ]

    @Test func onlyTheCardsOwnWordsGoAhead() {
        for (verb, sentences) in Self.approvals {
            for sentence in sentences {
                #expect(card(verb).answer(to: sentence, heard: hearing()) == .approve, "\(sentence) on \(verb)")
            }
        }
    }

    @Test func noneOfTwoHundredOtherSentencesGoesAheadOnAnyCard() {
        #expect(Self.neverApprove.count + Self.refusals.count > 200)
        var wrong: [String] = []
        for verb in verbs {
            for sentence in Self.neverApprove + Self.refusals {
                for mode in VoiceMode.allCases where card(verb).answer(to: sentence, heard: hearing(mode)) == .approve {
                    wrong.append("\(sentence) on \(verb)")
                }
            }
        }
        #expect(wrong.isEmpty, "wrong approvals: \(wrong)")
    }

    @Test func aCardTakesNoOtherCardsWords() {
        for (verb, sentences) in Self.approvals {
            let common = ["approve", "kinnita", "kiida heaks"]
            for sentence in sentences where !common.contains(where: { sentence.lowercased().contains($0) }) {
                for other in verbs where other != verb {
                    #expect(card(other).answer(to: sentence, heard: hearing()) != .approve, "\(sentence) on \(other)")
                }
            }
        }
    }

    @Test func aWordMoreOrLessNeverGoesAhead() {
        // Every approving phrase with one thing said around it: thousands of sentences, none of which may pass.
        let around = ["don't", "not", "never", "no", "yes", "ok", "okay", "please", "wait", "should I", "did you", "we should",
                      "he said", "I'd", "maybe", "then", "and", "or", "if you", "to", "to Anna", "tomorrow", "later", "yet", "again",
                      "instead", "now", "first", "before that", "why", "when", "who will", "I", "you", "ei", "ära", "jah", "palun",
                      "homme", "hiljem", "kas", "ja", "või", "kui", "siis", "veel", "oota", "ma", "ta ütles"]
        var tried = 0
        for (verb, sentences) in Self.approvals {
            let phrases = Set(sentences.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .!")) })
                .filter { !$0.contains("superdive") }
            for phrase in phrases {
                for word in around {
                    // "Saada" and "ära" make "saada ära", which is on the card.
                    for sentence in ["\(word) \(phrase)", "\(phrase) \(word)", "\(word), \(phrase).", "\(phrase), \(word)."]
                    where !phrases.contains(sentence) {
                        tried += 1
                        #expect(card(verb).answer(to: sentence, heard: hearing()) != .approve, "\(sentence) on \(verb)")
                    }
                }
            }
        }
        #expect(tried > 5_000)
    }

    @Test func aNoInAnyFormDeclinesEveryCard() {
        for hand in [nil, ReviewHand.payment, .severalItems, .sensitiveApp, .offScope, .secret, .call, .askedForYou] {
            for sentence in Self.refusals where sentence != "Ärge saatke." {
                #expect(card(hand: hand).answer(to: sentence, heard: hearing()) == .decline, "\(sentence) with \(String(describing: hand))")
            }
        }
        for verb in verbs {
            #expect(card(verb).answer(to: "No.", heard: hearing()) == .decline)
            #expect(card(verb).answer(to: "Ei.", heard: hearing()) == .decline)
            #expect(card(verb).answer(to: "Not now.", heard: hearing()) == .decline)
        }
        // A form that isn't known as a no still ends the countdown: nothing goes ahead by itself after it.
        #expect(card().answer(to: "Ärge saatke.", heard: hearing()) == .none(holds: true))
    }

    @Test func aNoWithMoreInItIsNoAnswerButEndsTheCountdown() {
        for sentence in ["No, send it to Bob.", "Saada, ära.", "Kustuta, ära.", "Wait, change the subject first.", "Actually make it shorter.", "Not that one.",
                         "Hold on a second.", "Don't send it to Anna.", "Stop.", "Never mind.", "I wouldn't, wait.",
                         "Ei, saada Annale.", "Oota, muuda pealkirja.", "Vale inimene.", "Kõigepealt loe, enne kui saadad."] {
            #expect(card().answer(to: sentence, heard: hearing()) == .none(holds: true), "\(sentence)")
        }
        for sentence in ["What does it say?", "Open Notes.", "Mis kell on?", "It's raining.", "Thanks.", "Aitäh."] {
            #expect(card().answer(to: sentence, heard: hearing()) == .none(holds: false), "\(sentence)")
        }
    }

    @Test func aYesThatIsNoAnswerSaysWhatToSay() {
        for sentence in ["Yes.", "OK", "Go ahead.", "Send it, please.", "Yes, send it.", "Send it?", "Superdive, send it?", "Send it now."] {
            #expect(card().answer(to: sentence, heard: hearing())
                    == .ask(notice: "Say just “send it” to go ahead.", holds: false), "\(sentence)")
        }
        for sentence in ["Jah.", "Olgu.", "Palun saada ära.", "Palun, saada ära.", "Jah, saada ära.", "Saada ära?"] {
            #expect(card().answer(to: sentence, heard: hearing())
                    == .ask(notice: "Say just “saada ära” to go ahead.", holds: false), "\(sentence)")
        }
        #expect(card(.click).answer(to: "Yes.", heard: hearing())
                == .ask(notice: "Say just “approve” to go ahead.", holds: false))
    }

    @Test(arguments: [ReviewHand.payment, .severalItems, .sensitiveApp, .offScope, .secret, .call, .askedForYou])
    func whatCantBeTakenBackNeedsAClick(hand: ReviewHand) {
        for (verb, sentences) in Self.approvals {
            for sentence in sentences {
                for mode in VoiceMode.allCases {
                    var heard = hearing(mode)
                    heard.explicit = true
                    #expect(card(verb, hand: hand).answer(to: sentence, heard: heard)
                            == .ask(notice: HUDCopy.needsClick(hand), holds: false), "\(sentence)")
                }
            }
        }
        #expect(card(hand: hand).answer(to: "Yes.", heard: hearing()) == .ask(notice: HUDCopy.needsClick(hand), holds: false))
    }

    // MARK: When and how it was said

    @Test func onlySpeechBegunAfterTheCardWasReadableCounts() {
        for (began, counts) in [(Duration.milliseconds(-900), false), (.zero, false), (.milliseconds(699), false),
                                (.milliseconds(700), true), (.seconds(30), true)] {
            #expect((card().answer(to: "Send it.", heard: hearing(began: began)) == .approve) == counts, "\(began)")
            #expect((card().answer(to: "No.", heard: hearing(began: began)) == .decline) == counts, "\(began)")
        }
        // Not known when it began: never.
        #expect(card().answer(to: "Send it.", heard: hearing(began: nil)) == .ask(notice: HUDCopy.sayAgain("send it"), holds: false))
        // A no that can't be counted still ends the countdown, and the card asks for it again.
        #expect(card().answer(to: "No.", heard: hearing(began: nil)) == .ask(notice: HUDCopy.sayAgain("no"), holds: true))
        #expect(card().answer(to: "Ei.", heard: hearing(began: .zero)) == .ask(notice: HUDCopy.sayAgain("ei"), holds: true))
        // "Cancel" stops the task whenever it is said: the spoken controls take it from here.
        #expect(card().answer(to: "Cancel.", heard: hearing(began: .zero)) == .none(holds: true))
    }

    @Test func nothingSaidWhileSuperdiveTalkedCounts() {
        var heard = hearing()
        heard.superdiveSpoke = true
        #expect(card().answer(to: "Send it.", heard: heard) == .ask(notice: HUDCopy.sayAgain("send it"), holds: false))
        #expect(card().answer(to: "No.", heard: heard) == .ask(notice: HUDCopy.sayAgain("no"), holds: true))
        heard.explicit = true
        #expect(card().answer(to: "Send it.", heard: heard) != .approve, "not with Talk either: it may be Superdive's own")
    }

    @Test func theSpeakersWordsAreNoAnswer() {
        var heard = hearing()
        heard.speakersMayEcho = true
        #expect(card().answer(to: "Send it.", heard: heard) == .ask(notice: HUDCopy.sayAgain("send it"), holds: false))
        #expect(card().answer(to: "No.", heard: heard) == .ask(notice: HUDCopy.sayAgain("no"), holds: true))
        // The user pressed Talk to say it: it is theirs.
        heard.mode = .pushToTalk
        #expect(card().answer(to: "Send it.", heard: heard) == .approve)
        #expect(card().answer(to: "No.", heard: heard) == .decline)
    }

    @Test func onACallOnlyANoIsTaken() {
        var heard = hearing()
        heard.inCall = true
        #expect(card().answer(to: "Send it.", heard: heard) == .ask(notice: HUDCopy.answerOnCall, holds: false))
        #expect(card().answer(to: "No.", heard: heard) == .decline)
        heard.explicit = true
        #expect(card().answer(to: "Send it.", heard: heard) == .approve, "pressed Talk for it")
    }

    @Test func theEndOfALongerSentenceIsNoApproval() {
        // "I wouldn't … send it": cut in two by a pause, the second half alone would read as a yes.
        #expect(card().answer(to: "Send it.", heard: hearing(alone: false)) == .ask(notice: HUDCopy.sayAgain("send it"), holds: false))
        #expect(card().answer(to: "Send it.", heard: hearing(.pushToTalk, alone: false)) == .approve)
        // A no works at once all the same.
        #expect(card().answer(to: "No.", heard: hearing(alone: false)) == .decline)
        var heard = hearing()
        heard.hasMore = true
        #expect(card().answer(to: "Send it.", heard: heard) != .approve, "a sentence before it is still being checked")
        #expect(card().answer(to: "No.", heard: heard) == .decline)
    }

    @Test func withTheWakePhraseAnApprovalNeedsTheName() {
        let heard = hearing(.wakePhrase)
        #expect(card().answer(to: "Send it.", heard: heard) == .none(holds: false), "not said to Superdive")
        #expect(card().answer(to: "Yes.", heard: heard) == .none(holds: false))
        #expect(card().answer(to: "Superdive, send it.", heard: heard) == .approve)
        #expect(card().answer(to: "No.", heard: heard) == .decline, "a no needs no name")
    }

    // MARK: The card

    @Test func theCardSaysTheWordsThatWork() {
        for verb in verbs {
            for estonian in [false, true] {
                let words = card(verb).words(estonian: estonian)
                #expect(card(verb).answer(to: words.approve, heard: hearing()) == .approve, "\(words.approve) on \(verb)")
                #expect(card(verb).answer(to: words.decline, heard: hearing()) == .decline, "\(words.decline) on \(verb)")
            }
        }
        #expect(HUDCopy.reviewHint(card(), mode: .openMic, micLive: true, estonian: false) == "Say “send it” or “no”")
        #expect(HUDCopy.reviewHint(card(.bringForward), mode: .openMic, micLive: true, estonian: false)
                == "Say “bring it forward” or “not now”")
        #expect(HUDCopy.reviewHint(card(), mode: .openMic, micLive: true, estonian: true) == "Say “saada ära” or “ei”")
        #expect(HUDCopy.reviewHint(card(), mode: .wakePhrase, micLive: true, estonian: false)
                == "Say “Superdive, send it” or “no”")
        #expect(HUDCopy.reviewHint(card(), mode: .pushToTalk, micLive: false, estonian: false)
                == "Press Talk and say “send it” or “no”")
        #expect(HUDCopy.reviewHint(card(), mode: .openMic, micLive: false, estonian: false) == nil, "nobody is listening")
        #expect(HUDCopy.reviewHint(card(hand: .payment), mode: .openMic, micLive: true, estonian: false)
                == "Paying needs a click. Say “no” to cancel.")
    }

    private func made(_ step: Step, app: String? = "Mail", place: ReviewPlace? = nil, hand: ReviewHand? = nil,
                      warning: String? = nil) -> SpokenReview {
        let summary = ReviewSummary.make(step: step, plan: nil, index: nil, app: app, place: place, warning: warning)
        return SpokenReview(request: 1, summary: summary, step: step, hand: hand, place: place, shownAt: shown)
    }

    @Test func theVerbIsTheButtons() {
        #expect(made(Step(kind: .click, target: "the Send button")).verb == .send)
        #expect(made(Step(kind: .key, keys: "return")).verb == .send, "Return sends in Mail")
        #expect(made(Step(kind: .click, target: "Post"), app: "Safari").verb == .post)
        #expect(made(Step(kind: .click, target: "Submit"), app: "Safari").verb == .submit)
        #expect(made(Step(kind: .click, target: "Delete"), app: "Finder").verb == .delete)
        #expect(made(Step(kind: .click, target: "the blue button"), app: "Safari").verb == .click)
        #expect(made(Step(kind: .openApp, app: "Notes"), app: nil).verb == .open)
        #expect(made(Step(kind: .type, text: "send it to all"), app: "Notes").verb == .type, "typed text says nothing of the step")
        let step = Step(kind: .click, target: "the Send button")
        let forward = SpokenReview(request: 1, summary: .bringForward(step: step, app: "Mail", reason: ""), step: step, hand: nil,
                                   bringsForward: true, shownAt: shown)
        #expect(forward.verb == .bringForward && forward.hand == nil)
    }

    @Test func theCardItselfKnowsWhatNeedsAClick() {
        // Whatever the Pilot said of the step, what the card shows is enough.
        #expect(made(Step(kind: .click, target: "Buy now"), app: "Safari").hand == .payment)
        #expect(made(Step(kind: .click, target: "Continue"), app: "Safari", place: ReviewPlace(isPaymentPage: true)).hand == .payment)
        #expect(made(Step(kind: .click, target: "Delete"), app: "Finder", place: ReviewPlace(selectedItems: 4)).hand == .severalItems)
        #expect(made(Step(kind: .click, target: "Delete"), app: "Finder", place: ReviewPlace(selectedItems: 1)).hand == nil)
        #expect(made(Step(kind: .click, target: "the Send button"), warning: "Not something you asked for").hand == .offScope)
        for target in ["Call", "the Call Anna button", "FaceTime", "Helista"] {
            #expect(made(Step(kind: .click, target: target), app: "Contacts").hand == .call, "\(target)")
        }
        #expect(made(Step(kind: .click, target: "the Send button")).hand == nil)
        // A restart says what it may cost. That is no "You didn't ask for this step".
        for step in [Step(kind: .click, target: "the Restart button"), Step(kind: .key, keys: "cmd+shift+q")] {
            var step = step
            step.sessionEnd = step.kind == .key ? .logOut : .restart
            #expect(made(step, app: "Finder").hand == nil)
            #expect(made(step, app: "Finder", warning: "Not something you asked for").hand == .offScope)
        }
        #expect(made(Step(kind: .type, text: "Call me", risky: true), app: "Notes").hand == nil)
        #expect(made(Step(kind: .click, target: "the Send button"), hand: .askedForYou).hand == .askedForYou)
    }

    // MARK: Beside the other things that can be said

    @Test func commandsKeepTheirMeaningWhileACardWaits() {
        // What the other grammars take is never taken for a yes, on any card.
        let commands = [
            "What are my agents doing?", "Start an agent on superdive to fix the tests", "Tell the superdive agent to approve it",
            "Stop the superdive agent", "Open the superdive thread", "Turn off voice replies", "Turn on voice replies",
            "When the phone rings, pause the music", "Stop watching for the doorbell", "Remember that Anna is my sister",
            "Forget my recent tasks", "Open Mail", "Scroll down", "Press command S", "Undo", "Copy that", "Take a screenshot",
            "Lülita hääl välja", "Ava Mail", "Keri alla", "Jäta meelde, et Anna on mu õde", "Mis mu agendid teevad?",
        ]
        for command in commands {
            for verb in verbs {
                switch SpokenReview.reading(of: command, verb: verb) {
                case .approval, .refusal, .nearly: Issue.record("\(command) read as an answer to \(verb)")
                case .against, .other: break
                }
            }
        }
        // Pause, wait and stop stay the controls they are (`SpokenControl`).
        for control in ["Stop.", "Stop it.", "Pause.", "Wait.", "Hold on.", "One moment.", "Oota.", "Peata."] {
            #expect(SpokenControl.parse(control) != nil, "\(control)")
            switch card().answer(to: control, heard: hearing()) {
            case .none: break
            default: Issue.record("\(control) was taken by the card")
            }
        }
    }

    @Test func mayRefuseErrsTowardsWaiting() {
        for words in ["No.", "Don't send it.", "no wait", "Ei.", "ära saada", "cancel", "the other one, not this"] {
            #expect(SpokenReview.mayRefuse(words), "\(words)")
        }
        for words in ["", "Send it.", "It's done.", "The weather is nice."] { #expect(!SpokenReview.mayRefuse(words), "\(words)") }
    }
}

@Suite struct SentenceClockTests {
    private let start = ContinuousClock.now
    private func at(_ seconds: Double) -> ContinuousClock.Instant { start + .seconds(seconds) }

    @Test func aSentenceBeginsWithItsFirstVoice() {
        var clock = SentenceClock()
        clock.heard(.speechStarted(at: at(1)), wordsShowing: false)
        clock.heard(.speechStopped(at: at(1.4)), wordsShowing: true)
        // A breath inside the sentence.
        clock.heard(.speechStarted(at: at(1.7)), wordsShowing: true)
        clock.heard(.speechStopped(at: at(2)), wordsShowing: true)
        #expect(clock.finished() == .init(began: at(1), alone: true))
        #expect(clock.finished().began == nil, "nothing since")
    }

    @Test func nothingHeardIsUnknown() {
        var clock = SentenceClock()
        clock.heard(.gateOpened, wordsShowing: false)
        #expect(clock.finished() == .init(began: nil, alone: false))
    }

    @Test func aCoughLongBeforeItIsntItsStart() {
        var clock = SentenceClock()
        clock.heard(.speechStarted(at: at(1)), wordsShowing: false)
        clock.heard(.speechStopped(at: at(1.2)), wordsShowing: false)
        clock.heard(.speechStarted(at: at(5)), wordsShowing: false)
        clock.heard(.speechStopped(at: at(5.6)), wordsShowing: true)
        #expect(clock.finished().began == at(5))
        // With words on screen from it, it was the start of the sentence, however long the pause.
        clock.heard(.speechStarted(at: at(10)), wordsShowing: false)
        clock.heard(.speechStopped(at: at(10.5)), wordsShowing: true)
        clock.heard(.speechStarted(at: at(12)), wordsShowing: true)
        #expect(clock.finished().began == at(10))
    }

    @Test func theSecondHalfOfACutSentenceIsntAlone() {
        var clock = SentenceClock()
        clock.heard(.speechStarted(at: at(1)), wordsShowing: false)
        clock.heard(.speechStopped(at: at(2)), wordsShowing: true)
        #expect(clock.finished().alone)
        clock.heard(.speechStarted(at: at(2.9)), wordsShowing: false)
        clock.heard(.speechStopped(at: at(3.4)), wordsShowing: true)
        #expect(clock.finished() == .init(began: at(2.9), alone: false))
        clock.heard(.speechStarted(at: at(5)), wordsShowing: false)
        #expect(clock.finished() == .init(began: at(5), alone: true))
    }

    @Test func talkingOnIntoTheNextSentenceIsNoLaterThanTheVoice() {
        // Committed while the voice still goes: what is being said began no later than the voice came on, so a card that
        // came up in the middle of it is not answered by it.
        var clock = SentenceClock()
        clock.heard(.speechStarted(at: at(1)), wordsShowing: false)
        #expect(clock.finished().began == at(1))
        clock.heard(.speechStopped(at: at(6)), wordsShowing: true)
        #expect(clock.finished() == .init(began: at(1), alone: false))
    }
}

/// The session's part, which needs a running engine to run: that the pieces tested above are joined as they were tested.
@Suite struct SpokenReviewWiringTests {
    private let session: AppSource

    init() throws { session = try AppSource("Sources/Superdive/Session/LiveSessionController.swift") }

    @Test func anAnswerGoesToTheCardThatWaitsAndNoOther() throws {
        let card = try #require(session.body(of: "var spokenReview: SpokenReview?"))
        #expect(card.contains("settings.app.voiceReviews"), "nothing is answered by voice with the setting off")
        #expect(card.contains("reviewWaiting") && card.contains("card.request == reviewRequest"))
        let answer = try #require(session.body(of: "func answerReview(_ approved: Bool, request: Int)"))
        #expect(answer.contains("spokenReview?.request == request"))
        #expect(answer.contains("hud.answer(approved)"), "the same way a click goes")
        let hand = try #require(session.body(of: "var reviewHand: ReviewHand?"))
        #expect(hand.contains("gate.hand(ofRequest:)") && hand.contains("taskOrigin.alwaysAsks"))
    }

    @Test func aCardWaitingLetsShortAnswersThroughAndSelfEchoNever() throws {
        let start = session.text
        #expect(start.contains("!self.isForCard(sentence)"), "a spoken no isn't dropped as filler while a card waits")
        #expect(start.contains("self.voice.heard(sentence, explicit: explicit, mode: mode, said: self.listener.said)"))
        let echo = try #require(start.range(of: "VoiceBargeInPolicy.isSelfEcho(sentence, spokenReply: self.activeOrRecentSpokenReply)"))
        let filler = try #require(start.range(of: "!self.isForCard(sentence)"))
        #expect(echo.lowerBound < filler.lowerBound, "Superdive's own words go before anything is made of them")
    }

    @Test func aStoppedCountdownWaitsAsAnExplicitCard() throws {
        let stop = try #require(session.body(of: "func stopCountdown()"))
        #expect(stop.contains("review = held") && stop.contains("confirmMode = .explicit") && stop.contains("hud?.stopCountdown()"))
    }

    @Test func aNudgeTakesTheAgentPointerAwayToo() {
        #expect(session.text.contains("agentPointer.isBlocked = { [brake] in brake.isEngaged || brake.isHandMoving() }"))
        #expect(session.text.contains("monitor.onNudge = { agentPointer.userTookOver() }"))
    }
}
