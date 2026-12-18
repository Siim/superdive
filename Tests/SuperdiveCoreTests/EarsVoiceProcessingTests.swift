import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct VoiceProcessingPolicyTests {
    let start = ContinuousClock.now
    func at(_ seconds: Int) -> ContinuousClock.Instant { start + .seconds(seconds) }

    @Test func onlyTheBuiltInSpeakersWhileAnotherAppPlays() {
        var policy = VoiceProcessingPolicy()
        let quiet = policy.wants(route: .builtInSpeakers, otherAudioPlaying: false, at: at(0))
        let playing = policy.wants(route: .builtInSpeakers, otherAudioPlaying: true, at: at(1))
        #expect(!quiet, "nothing playing")
        #expect(playing)
        for route in [OutputRoute.externalSpeakers, .headphones, .bluetooth, .external, .unknown] {
            var other = VoiceProcessingPolicy()
            let wanted = other.wants(route: route, otherAudioPlaying: true, at: at(0))
            #expect(!wanted, "\(route): the mic can't hear it, or the Mac can't tell (headphones in a display's jack)")
        }
    }

    @Test func itStaysOnThroughAShortPauseThenGoesOff() {
        var policy = VoiceProcessingPolicy()
        _ = policy.wants(route: .builtInSpeakers, otherAudioPlaying: true, at: at(0))
        let betweenTracks = policy.wants(route: .builtInSpeakers, otherAudioPlaying: false, at: at(9))
        let afterTen = policy.wants(route: .builtInSpeakers, otherAudioPlaying: false, at: at(10))
        #expect(betweenTracks, "between tracks")
        #expect(!afterTen)
        _ = policy.wants(route: .builtInSpeakers, otherAudioPlaying: true, at: at(20))
        let headset = policy.wants(route: .bluetooth, otherAudioPlaying: false, at: at(21))
        let back = policy.wants(route: .builtInSpeakers, otherAudioPlaying: false, at: at(22))
        #expect(!headset, "a headset connected: off at once")
        #expect(!back, "and the pause is forgotten")
    }

    @Test func onlyAnotherAppsSoundBlocksTheOpenMicNeverSuperdivesOwnReply() {
        // Live 2026-12-18: every spoken reply marked the speakers unprotected for 8 s, and the user's next command,
        // said right after it, was dropped as "the speakers". Own speech isn't another app's: the self-echo check has
        // its words.
        #expect(VoiceProcessingPolicy.speakersUnprotected(route: .builtInSpeakers, otherAppPlaying: true,
                                                          voiceProcessing: false))
        #expect(VoiceProcessingPolicy.speakersUnprotected(route: .externalSpeakers, otherAppPlaying: true,
                                                          voiceProcessing: false))
        #expect(!VoiceProcessingPolicy.speakersUnprotected(route: .builtInSpeakers, otherAppPlaying: false,
                                                           voiceProcessing: false),
                "only Superdive speaking (or nothing playing): the open mic keeps listening")
        #expect(!VoiceProcessingPolicy.speakersUnprotected(route: .builtInSpeakers, otherAppPlaying: true,
                                                           voiceProcessing: true), "echo cancellation is on")
        for route in [OutputRoute.headphones, .bluetooth, .external, .unknown] {
            #expect(!VoiceProcessingPolicy.speakersUnprotected(route: route, otherAppPlaying: true,
                                                               voiceProcessing: false), "\(route)")
        }
    }

    @Test func aRouteWhereItFailedIsNotTriedAgainUntilSomethingChanges() {
        var policy = VoiceProcessingPolicy()
        let first = policy.wants(route: .builtInSpeakers, otherAudioPlaying: true, at: at(0))
        #expect(first)
        policy.failed(on: .builtInSpeakers, at: at(0))
        let retried = policy.wants(route: .builtInSpeakers, otherAudioPlaying: true, at: at(1))
        #expect(!retried, "the plain engine stays: no rebuild every second")
        let headphones = policy.wants(route: .headphones, otherAudioPlaying: true, at: at(2))
        let backOnSpeakers = policy.wants(route: .builtInSpeakers, otherAudioPlaying: true, at: at(3))
        #expect(!headphones)
        #expect(backOnSpeakers, "a new route tries again")
        policy.failed(on: .builtInSpeakers, at: at(10))
        let stillFailed = policy.wants(route: .builtInSpeakers, otherAudioPlaying: true, at: at(69))
        let aMinuteOn = policy.wants(route: .builtInSpeakers, otherAudioPlaying: true, at: at(70))
        #expect(!stillFailed)
        #expect(aMinuteOn, "and so does a minute later")
    }
}
