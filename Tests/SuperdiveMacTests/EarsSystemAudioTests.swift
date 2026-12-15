import CoreMedia
import Testing
@testable import SuperdiveMac

@Suite struct EarsSystemAudioTests {
    @Test func capturesMono48kHzAudioWithATinyVideoStream() {
        let configuration = SystemAudioSource.configuration()
        #expect(configuration.capturesAudio)
        #expect(configuration.excludesCurrentProcessAudio)
        #expect(configuration.sampleRate == 48_000)
        #expect(configuration.channelCount == 1)
        #expect(configuration.width == 2 && configuration.height == 2)
        #expect(configuration.minimumFrameInterval == CMTime(value: 1, timescale: 1))
        #expect(!SystemAudioSource.configuration(excludesOwnAudio: false).excludesCurrentProcessAudio)
    }
}
