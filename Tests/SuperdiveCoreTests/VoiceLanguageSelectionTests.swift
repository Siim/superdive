import Foundation
import SuperdiveCore
import Testing

@Suite("Per-Language ElevenLabs Voice Selection")
struct VoiceLanguageSelectionTests {
    @Test func resolvesPerLanguageVoiceOverrideAndFallsBackToDefault() throws {
        var settings = VoiceReplySettings(
            enabled: true,
            voiceID: "voice_english_primary",
            languageVoiceIDs: ["et-EE": "voice_estonian_custom"]
        )

        #expect(settings.voiceID(for: "et") == "voice_estonian_custom")
        #expect(settings.voiceID(for: "ET-ee") == "voice_estonian_custom")
        #expect(settings.voiceID(for: "en") == "voice_english_primary")
        #expect(settings.voiceID(for: nil) == "voice_english_primary")

        // Request URL embeds the language-specific voice ID.
        let etRequest = try VoiceReplyCodec.request(
            text: "Avasin Safari.",
            settings: settings,
            languageCode: "et",
            apiKey: "test-key"
        )
        #expect(etRequest.url?.path.contains("/v1/text-to-speech/voice_estonian_custom/stream") == true)

        let enRequest = try VoiceReplyCodec.request(
            text: "Opened Safari.",
            settings: settings,
            languageCode: "en",
            apiKey: "test-key"
        )
        #expect(enRequest.url?.path.contains("/v1/text-to-speech/voice_english_primary/stream") == true)

        // Clearing override falls back cleanly.
        settings.setVoiceID("   ", for: "et")
        #expect(settings.customVoiceID(for: "et") == nil)
        #expect(settings.voiceID(for: "et") == "voice_english_primary")
    }

    @Test func languageVoiceIDsRoundTripAndDecodeLegacyPayloads() throws {
        var original = VoiceReplySettings(enabled: true, voiceID: "voice_en")
        original.setVoiceID("voice_et_custom_123", for: "et")

        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(VoiceReplySettings.self, from: encoded)
        #expect(decoded == original)
        #expect(decoded.voiceID(for: "et") == "voice_et_custom_123")

        // Legacy payload without languageVoiceIDs decodes cleanly with empty map.
        let legacyJSON = Data(#"{"enabled":true,"voiceID":"voice_en","modelID":"eleven_v4_turbo","speed":1.0,"speakReplies":true}"#.utf8)
        let legacy = try JSONDecoder().decode(VoiceReplySettings.self, from: legacyJSON)
        #expect(legacy.languageVoiceIDs.isEmpty)
        #expect(legacy.voiceID(for: "et") == "voice_en")
    }

    @Test func detectsPrimaryVsSecondaryLanguageForBilingualReplies() {
        #expect(VoiceReplyCodec.detectLanguage(
            of: "Superdive häälvastused on valmis.",
            primaryLanguage: "en",
            secondaryLanguage: "et"
        ) == "et")
        #expect(VoiceReplyCodec.detectLanguage(
            of: "Kõik on tehtud ja kiri on saadetud.",
            primaryLanguage: "en",
            secondaryLanguage: "et"
        ) == "et")
        #expect(VoiceReplyCodec.detectLanguage(
            of: "I opened Safari and checked your latest messages.",
            primaryLanguage: "en",
            secondaryLanguage: "et"
        ) == "en")
        // Without a secondary language, keeps primary cleanly.
        #expect(VoiceReplyCodec.detectLanguage(
            of: "Tere!",
            primaryLanguage: "en",
            secondaryLanguage: nil
        ) == "en")
    }
}
