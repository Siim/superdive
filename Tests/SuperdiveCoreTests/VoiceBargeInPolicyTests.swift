import Foundation
import SuperdiveCore
import Testing

@Suite("Voice Barge-In & Self-Speaking VAD Protection")
struct VoiceBargeInPolicyTests {
    @Test func ignoresScribeNonSpeechNoiseTagsAndPunctuation() {
        let noisePartials = [
            "(clicking)",
            "(keyboard typing)",
            "[music]",
            "(background noise)",
            "...",
            "  *cough*  ",
            "(sigh) , ",
        ]
        for partial in noisePartials {
            #expect(!VoiceBargeInPolicy.shouldInterrupt(
                partial: partial,
                spokenReply: "I opened Safari and loaded your inbox.",
                isPushToTalk: false
            ), "Expected noise tag '\(partial)' not to interrupt TTS")
        }
    }

    @Test func ignoresSingleWordAmbientHallucinationsOnOpenMic() {
        for stray in ["um", "uh", "hmm", "yeah", "you", "Thank you.", "okay", "ja", "noh"] {
            #expect(!VoiceBargeInPolicy.shouldInterrupt(
                partial: stray,
                spokenReply: "Here is the summary of your unread messages.",
                isPushToTalk: false
            ), "Expected stray word '\(stray)' not to interrupt open-mic TTS")
        }
    }

    @Test func ignoresSelfEchoOfSuperdivesOwnSpokenReply() {
        let spoken = "I opened Safari and checked your latest pull requests."
        #expect(VoiceBargeInPolicy.isSelfEcho("opened Safari and checked", spokenReply: spoken))
        #expect(!VoiceBargeInPolicy.shouldInterrupt(
            partial: "I opened Safari and checked your latest",
            spokenReply: spoken,
            isPushToTalk: false
        ))
        #expect(!VoiceBargeInPolicy.shouldInterrupt(
            partial: "pull requests",
            spokenReply: spoken,
            isPushToTalk: false
        ))
    }

    @Test func explicitInterruptCommandsCutOffImmediately() {
        let spoken = "I opened Safari and checked your latest pull requests."
        for cmd in ["Stop", "wait", "Quiet!", "hold on", "cancel", "peata", "oota", "aitab"] {
            #expect(VoiceBargeInPolicy.shouldInterrupt(
                partial: cmd,
                spokenReply: spoken,
                isPushToTalk: false
            ), "Expected explicit interrupt '\(cmd)' to stop TTS immediately")
        }
    }

    @Test func sustainedHumanSpeechInterruptsOnOpenMic() {
        let spoken = "I opened Safari and checked your latest pull requests."
        #expect(VoiceBargeInPolicy.shouldInterrupt(
            partial: "open Notes instead",
            spokenReply: spoken,
            isPushToTalk: false
        ))
        #expect(VoiceBargeInPolicy.shouldInterrupt(
            partial: "click compose",
            spokenReply: spoken,
            isPushToTalk: false
        ))
    }

    @Test func pushToTalkInterruptsImmediatelyOnRealWord() {
        let spoken = "I opened Safari."
        #expect(VoiceBargeInPolicy.shouldInterrupt(
            partial: "Notes",
            spokenReply: spoken,
            isPushToTalk: true
        ))
        #expect(!VoiceBargeInPolicy.shouldInterrupt(
            partial: "(clicking)",
            spokenReply: spoken,
            isPushToTalk: true
        ))
    }

    @Test func selfSpeakingGateRejectsQuietBackgroundNoiseButPassesLoudSpeech() {
        let rate = 16_000.0
        let samplesPerBuffer = 1_600 // 100 ms
        func makeTone(amplitude: Float, buffers: Int) -> [[Float]] {
            (0..<buffers).map { b in
                (0..<samplesPerBuffer).map { i in
                    let t = Double(b * samplesPerBuffer + i) / rate
                    return amplitude * Float(sin(2 * Double.pi * 1000 * t))
                }
            }
        }

        var gate = SpeechGate<Int>()
        gate.setSelfSpeaking(true)
        var t = ContinuousClock.now
        var openedOnQuiet = false
        for buf in makeTone(amplitude: 0.010, buffers: 8) {
            t += .milliseconds(100)
            let out = buf.withUnsafeBufferPointer { gate.feed($0, sampleRate: rate, payload: 1, end: t) }
            if out.activity.contains(.gateOpened) { openedOnQuiet = true }
        }
        #expect(!openedOnQuiet, "Quiet -40 dBFS ambient sound must not open gate while Superdive is speaking")

        var openedOnLoud = false
        for buf in makeTone(amplitude: 0.12, buffers: 6) {
            t += .milliseconds(100)
            let out = buf.withUnsafeBufferPointer { gate.feed($0, sampleRate: rate, payload: 2, end: t) }
            if out.activity.contains(.gateOpened) { openedOnLoud = true }
        }
        #expect(openedOnLoud, "Clear close-mic human speech must still open the gate for intentional barge-in")
    }
}
