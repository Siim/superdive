import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct VoiceReplySettingsTests {
    @Test func curatedVoicesIncludeGeorgeDefaultAndAllSixMultilingualPresets() {
        #expect(VoicePreset.curated.count == 6)
        #expect(VoicePreset.default.id == "JBFqnCBsd6RMkjVDRZzb")
        #expect(VoicePreset.default.name == "George")
        #expect(VoicePreset.default.note == "Warm, clear multilingual")

        let expected: [(String, String, String)] = [
            ("JBFqnCBsd6RMkjVDRZzb", "George", "Warm, clear multilingual"),
            ("EXAVITQu4vr4xnSDxMaL", "Sarah", "Natural, articulate multilingual"),
            ("9BWtsMINqrJLrRacOk9x", "Aria", "Expressive multilingual"),
            ("TX3LPaxmHKxFdv7VOQHJ", "Liam", "Crisp, conversational"),
            ("FGY2WhTYpPnrIDTdsKH5", "Laura", "Friendly, calm"),
            ("CwhRBWXzGAHq8TQ4Fs17", "Roger", "Deep, steady"),
        ]
        for (preset, want) in zip(VoicePreset.curated, expected) {
            #expect(preset.id == want.0)
            #expect(preset.name == want.1)
            #expect(preset.note == want.2)
            #expect(VoicePreset.find(id: want.0) == preset)
        }
    }

    @Test func curatedModelsDefaultToElevenV4TurboWithEstonianSupport() {
        #expect(VoiceReplySettings.defaultModelID == "eleven_v4_turbo")
        #expect(VoiceModelPreset.default.id == "eleven_v4_turbo")
        #expect(VoiceModelPreset.curated.map(\.id) == [
            "eleven_v4_turbo",
            "eleven_v4",
            "eleven_v3",
            "eleven_flash_v2_5",
            "eleven_multilingual_v2",
        ])

        #expect(VoiceModelPreset.find(id: "eleven_v4_turbo")?.supportsEstonian == true)
        #expect(VoiceModelPreset.find(id: "eleven_v4")?.supportsEstonian == true)
        #expect(VoiceModelPreset.find(id: "eleven_v3")?.supportsEstonian == true)
        #expect(VoiceModelPreset.find(id: "eleven_flash_v2_5")?.supportsEstonian == false)
        #expect(VoiceModelPreset.find(id: "eleven_multilingual_v2")?.supportsEstonian == false)
    }

    @Test func fallbackModelChainProgressesV4TurboToV3ToMultilingualV2() {
        #expect(VoiceReplySettings.nextFallbackModel(after: "eleven_v4_turbo") == "eleven_v3")
        #expect(VoiceReplySettings.nextFallbackModel(after: "eleven_v4") == "eleven_v3")
        #expect(VoiceReplySettings.nextFallbackModel(after: "eleven_v3") == "eleven_multilingual_v2")
        #expect(VoiceReplySettings.nextFallbackModel(after: "eleven_v3_conversational") == "eleven_multilingual_v2")
        #expect(VoiceReplySettings.nextFallbackModel(after: "eleven_flash_v2_5") == "eleven_multilingual_v2")
        #expect(VoiceReplySettings.nextFallbackModel(after: "eleven_multilingual_v2") == nil)
        #expect(VoiceReplySettings.nextFallbackModel(after: "custom_future_model") == "eleven_v3")
    }

    @Test func settingsDefaultsAndCodableRoundTrip() throws {
        let defaults = VoiceReplySettings()
        #expect(defaults.enabled == false)
        #expect(defaults.voiceID == "JBFqnCBsd6RMkjVDRZzb")
        #expect(defaults.modelID == "eleven_v4_turbo")
        #expect(defaults.speed == 1.0)
        #expect(defaults.speakReplies == true)
        #expect(defaults.selectedVoicePreset?.name == "George")
        #expect(defaults.selectedModelPreset?.id == "eleven_v4_turbo")

        let custom = VoiceReplySettings(
            enabled: true,
            voiceID: "EXAVITQu4vr4xnSDxMaL",
            modelID: VoiceReplySettings.v3ModelID,
            speed: 1.15,
            speakReplies: false
        )
        let data = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(VoiceReplySettings.self, from: data)
        #expect(decoded == custom)
    }

    @Test func backwardCompatibleDecodeDefaultsMissingKeysAndClampsSpeed() throws {
        let emptyDecoded = try JSONDecoder().decode(VoiceReplySettings.self, from: Data("{}".utf8))
        #expect(emptyDecoded == VoiceReplySettings())

        let highSpeedJSON = Data(#"{"enabled":true,"speed":2.5,"voiceID":"   ","modelID":""}"#.utf8)
        let highDecoded = try JSONDecoder().decode(VoiceReplySettings.self, from: highSpeedJSON)
        #expect(highDecoded.enabled == true)
        #expect(highDecoded.speed == 1.2)
        #expect(highDecoded.voiceID == VoiceReplySettings.defaultVoiceID)
        #expect(highDecoded.modelID == VoiceReplySettings.defaultModelID)
        #expect(highDecoded.speakReplies == true)

        let lowSpeedJSON = Data(#"{"speed":0.25}"#.utf8)
        let lowDecoded = try JSONDecoder().decode(VoiceReplySettings.self, from: lowSpeedJSON)
        #expect(lowDecoded.speed == 0.7)

        #expect(VoiceReplySettings.clampSpeed(.nan) == 1.0)
        #expect(VoiceReplySettings.clampSpeed(.infinity) == 1.0)
        #expect(VoiceReplySettings(speed: 9.0).speed == 1.2)
        #expect(VoiceReplySettings(speed: -1.0).speed == 0.7)
    }
}

@Suite struct VoiceReplyCodecTests {
    @Test func sanitizeStripsMarkdownAndCollapsesWhitespace() {
        let raw = """
        ### Summary ##

        **Done!** Opened *Safari* and checked `VoiceReplySettings` on [Superdive](https://superdive.app).
        > Also see [Swift (language)](https://en.wikipedia.org/wiki/Swift_(programming_language)) and ![chart](https://example.com/a.png).

        ```swift
        print("ok")
        ```

        ---
        Kept snake_case_name, PR #42, and C# intact with __bold__ and _italic_ and ~~old~~.
        """
        let clean = VoiceReplyCodec.sanitize(raw)
        #expect(clean == "Summary Done! Opened Safari and checked VoiceReplySettings on Superdive. Also see Swift (language) and chart. print(\"ok\") Kept snake_case_name, PR #42, and C# intact with bold and italic and old.")
    }

    @Test func sanitizeTruncatesAtSentenceAndWordBoundaries() {
        let sentences = "First sentence is complete. Second sentence is much longer and goes well beyond the character cap."
        let sentenceCut = VoiceReplyCodec.sanitize(sentences, maxCharacters: 40)
        #expect(sentenceCut == "First sentence is complete.")

        // Decimals like 3.14 must not be mistaken for sentence endings.
        let withDecimal = "Version 3.14 is now installed on your Mac and ready for daily use right away"
        let wordCut = VoiceReplyCodec.sanitize(withDecimal, maxCharacters: 30)
        #expect(wordCut == "Version 3.14 is now installed…")
        #expect((wordCut?.count ?? 999) <= 30)

        // Single unbroken token still truncates safely within maxCharacters.
        let giantWord = String(repeating: "a", count: 80)
        let hardCut = VoiceReplyCodec.sanitize(giantWord, maxCharacters: 12)
        #expect(hardCut == "aaaaaaaaaaa…")
        #expect(hardCut?.count == 12)
    }

    @Test func sanitizeReturnsNilWhenEmptyOrWithoutAlphanumerics() {
        for input in ["", "   \n\t  ", "***", "```", "###   ", "---", "🎉🔥", "[](https://example.com)", "...!?"] {
            #expect(VoiceReplyCodec.sanitize(input) == nil, "Expected nil for \(input.debugDescription)")
        }
        #expect(VoiceReplyCodec.sanitize("Hello", maxCharacters: 0) == nil)
    }

    @Test func requestBuildsURLHeadersAndJSONBodyForDefaultV4TurboPCM() throws {
        var settings = VoiceReplySettings()
        settings.speed = 1.8 // should clamp to 1.2 in request body
        let request = try VoiceReplyCodec.request(
            text: "Tere maailm!",
            settings: settings,
            languageCode: "et-EE",
            format: .pcm24000,
            apiKey: "el_test_key"
        )

        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://api.elevenlabs.io/v1/text-to-speech/JBFqnCBsd6RMkjVDRZzb/stream?output_format=pcm_24000")
        #expect(request.value(forHTTPHeaderField: "xi-api-key") == "el_test_key")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/octet-stream")
        #expect(request.networkServiceType == .responsiveData)
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.timeoutInterval == 15)

        let json = try decodeJSONObject(request.httpBody)
        #expect(json["text"] as? String == "Tere maailm!")
        #expect(json["model_id"] as? String == "eleven_v4_turbo")
        #expect(json["language_code"] as? String == "et")

        let voiceSettings = try #require(json["voice_settings"] as? [String: Any])
        #expect(voiceSettings["stability"] as? Double == 0.45)
        #expect(voiceSettings["similarity_boost"] as? Double == 0.75)
        #expect(voiceSettings["speed"] as? Double == 1.2)
    }

    @Test func requestMP3HeadersCustomBaseURLAndLanguageCodeSupportPerModel() throws {
        let customBase = URL(string: "https://proxy.example.com/el")!

        // Models supporting language_code pass it when non-empty.
        for model in ["eleven_v4_turbo", "eleven_v4", "eleven_v3", "eleven_flash_v2_5"] {
            let settings = VoiceReplySettings(voiceID: "EXAVITQu4vr4xnSDxMaL", modelID: model, speed: 0.9)
            let req = try VoiceReplyCodec.request(
                text: "Hello",
                settings: settings,
                languageCode: "EN",
                format: .mp3,
                apiKey: "secret",
                baseURL: customBase
            )
            #expect(req.url?.absoluteString == "https://proxy.example.com/el/v1/text-to-speech/EXAVITQu4vr4xnSDxMaL/stream?output_format=mp3_44100_128")
            #expect(req.value(forHTTPHeaderField: "Accept") == "audio/mpeg")
            let json = try decodeJSONObject(req.httpBody)
            #expect(json["model_id"] as? String == model)
            #expect(json["language_code"] as? String == "en")
        }

        // Legacy multilingual_v2 omits language_code, and blank/"auto" language codes are omitted for all models.
        let legacyReq = try VoiceReplyCodec.request(
            text: "Hello",
            settings: VoiceReplySettings(modelID: VoiceReplySettings.richModelID),
            languageCode: "et",
            apiKey: "secret"
        )
        let legacyJSON = try decodeJSONObject(legacyReq.httpBody)
        #expect(legacyJSON["language_code"] == nil)

        for blankLang in [nil, "", "   ", "auto", "AUTO"] as [String?] {
            let req = try VoiceReplyCodec.request(
                text: "Hello",
                settings: VoiceReplySettings(),
                languageCode: blankLang,
                apiKey: "secret"
            )
            let json = try decodeJSONObject(req.httpBody)
            #expect(json["language_code"] == nil)
        }
    }

    @Test func requestValidatesKeyTextAndVoiceID() {
        let settings = VoiceReplySettings()
        #expect(throws: SuperdiveError.missingKey("ElevenLabs")) {
            _ = try VoiceReplyCodec.request(text: "Hello", settings: settings, apiKey: "   ")
        }
        #expect(throws: SuperdiveError.self) {
            _ = try VoiceReplyCodec.request(text: "   ", settings: settings, apiKey: "key")
        }
        #expect(throws: SuperdiveError.self) {
            _ = try VoiceReplyCodec.request(
                text: "Hello",
                settings: VoiceReplySettings(voiceID: "../evil"),
                apiKey: "key"
            )
        }
    }

    private func decodeJSONObject(_ data: Data?) throws -> [String: Any] {
        let body = try #require(data)
        return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }
}

@Suite struct VoiceReplyCommandTests {
    @Test func parsesEnglishAndEstonianEnableCommandsWithFillers() {
        let positives = [
            "turn on voice",
            "Turn voice on!",
            "Superdive, enable voice please.",
            "Hey Superdive, voice on",
            "voice replies on",
            "speak answers",
            "Can you speak replies, please?",
            "talk to me",
            "read answers aloud",
            "unmute voice",
            "lülita hääl sisse",
            "Palun lülita hääl sisse, Superdive!",
            "hääl sisse",
            "räägi vastused ette",
            "pane hääl sisse palun",
            "Kuule, pane hääl sisse.",
        ]
        for utterance in positives {
            #expect(VoiceReplyCommand.parse(utterance) == .enable, "Expected .enable for \(utterance.debugDescription)")
        }
    }

    @Test func parsesEnglishAndEstonianDisableCommandsWithFillers() {
        let positives = [
            "turn off voice",
            "turn voice off please",
            "Superdive, disable voice!",
            "voice off",
            "voice replies off",
            "mute voice",
            "mute replies",
            "silent mode",
            "no voice",
            "don't talk",
            "don\u{2019}t talk, please",
            "dont talk",
            "stop talking",
            "lülita hääl välja",
            "hääl välja, palun",
            "pane hääl välja",
            "Ära räägi!",
            "vaiki",
            "Superdive, vaiki palun.",
        ]
        for utterance in positives {
            #expect(VoiceReplyCommand.parse(utterance) == .disable, "Expected .disable for \(utterance.debugDescription)")
        }
    }

    @Test func parsesEnglishAndEstonianMuteNowCommands() {
        let positives = [
            "be quiet",
            "Hey, be quiet please!",
            "quiet",
            "shush",
            "hush",
            "shut up",
            "Superdive, shut up right now",
            "ole vait",
            "Ole vait, palun!",
            "tasa",
            "Tasa!",
        ]
        for utterance in positives {
            #expect(VoiceReplyCommand.parse(utterance) == .muteNow, "Expected .muteNow for \(utterance.debugDescription)")
        }
    }

    @Test func neverCollidesWithUnrelatedTasksOrControls() {
        let negatives = [
            "",
            "   ",
            "please",
            "Superdive",
            "mute Spotify",
            "mute the microphone",
            "mute",
            "turn off voice memos",
            "open Voice Memos",
            "turn on VoiceOver",
            "turn off voice control in System Settings",
            "talk to Anna on Slack",
            "talk to me about Swift concurrency",
            "don't talk to Bob",
            "be quiet about the surprise",
            "quiet hours in Settings",
            "stop",
            "wait",
            "pause",
            "resume",
            "räägi mulle ilmast",
            "pane muusika vaiksemaks",
            "vaigista Spotify",
        ]
        for utterance in negatives {
            #expect(VoiceReplyCommand.parse(utterance) == nil, "Expected nil for \(utterance.debugDescription)")
        }
    }
}

@Suite struct SentenceSplittingAndEstonianSpeechNormalizerTests {
    @Test func splitsNaturalSentencesWhilePreservingDecimalsAbbreviationsAndEstonianOrdinals() {
        #expect(
            VoiceReplyCodec.splitSentences("Opened Safari. Checked version 3.14 for Dr. Smith! Ready now?")
                == ["Opened Safari.", "Checked version 3.14 for Dr. Smith!", "Ready now?"]
        )
        #expect(
            VoiceReplyCodec.splitSentences("Koosolek on 21. detsembril kl. 14:30. Kõik on valmis.")
                == ["Koosolek on 21. detsembril kl. 14:30.", "Kõik on valmis."]
        )
        #expect(
            VoiceReplyCodec.splitSentences("Single short reply.")
                == ["Single short reply."]
        )
    }

    @Test func autoModeDetectsEstonianEvenWithNumbersAndEnglishAppNames() {
        #expect(
            VoiceReplyCodec.detectLanguage(
                of: "Kell on 15:00 ja 18% on valmis.",
                primaryLanguage: nil,
                secondaryLanguage: nil
            ) == "et"
        )
        #expect(
            VoiceReplyCodec.detectLanguage(
                of: "Tulemus on 84.",
                primaryLanguage: nil,
                secondaryLanguage: nil
            ) == "et"
        )
        #expect(
            VoiceReplyCodec.detectLanguage(
                of: "Your 3:00 PM meeting is ready.",
                primaryLanguage: nil,
                secondaryLanguage: nil
            ) == "en"
        )
    }

    @Test func normalizesAmericanTimesCurrenciesPercentagesUnitsAndNumbersToEstonian() {
        // American 12-hour clock -> Estonian 24-hour spoken time without duplicating "kell".
        #expect(
            EstonianSpeechNormalizer.normalize("Koosolek on kell 3:00 PM.")
                == "Koosolek on kell viisteist."
        )
        #expect(
            EstonianSpeechNormalizer.normalize("Äratus on 9:30 AM ja lõuna 12:15 PM.")
                == "Äratus on kell üheksa kolmkümmend ja lõuna kell kaksteist viisteist."
        )
        #expect(
            EstonianSpeechNormalizer.normalize("Kell on 14:05.")
                == "Kell on neliteist null viis."
        )

        // Currencies (US dollars with commas/decimals & Euros).
        #expect(
            EstonianSpeechNormalizer.normalize("Hind on $49.99 ja $1,200.")
                == "Hind on nelikümmend üheksa dollarit ja üheksakümmend üheksa senti ja tuhat kakssada dollarit."
        )
        #expect(
            EstonianSpeechNormalizer.normalize("Kokku 24,50 € ja 1 EUR.")
                == "Kokku kakskümmend neli eurot ja viiskümmend senti ja üks euro."
        )

        // Percentages, units, math, ranges, ordinals, and American comma thousands.
        #expect(
            EstonianSpeechNormalizer.normalize("Valmis on 18% ja 3.5%.")
                == "Valmis on kaheksateist protsenti ja kolm koma viis protsenti."
        )
        #expect(
            EstonianSpeechNormalizer.normalize("Kiirus on 150 ms ja maht 2.4 MB.")
                == "Kiirus on sada viiskümmend millisekundit ja maht kaks koma neli megabaiti."
        )
        #expect(
            EstonianSpeechNormalizer.normalize("Arvutan 12 × 7 = 84.")
                == "Arvutan kaksteist korda seitse võrdub kaheksakümmend neli."
        )
        #expect(
            EstonianSpeechNormalizer.normalize("1st koht, 3–5 päeva, 1,234,567 kirjet, tulemus on 84.")
                == "esimene koht, kolm kuni viis päeva, üks miljon kakssada kolmkümmend neli tuhat viissada kuuskümmend seitse kirjet, tulemus on kaheksakümmend neli."
        )
        // Preserves Estonian inflected case contexts (`5. mail`, `3 minutiga`, `2 tunni pärast`) so ElevenLabs
        // declines them natively in Estonian instead of forcing wrong nominative words.
        #expect(
            EstonianSpeechNormalizer.normalize("Koosolek on 5. mail, valmis 3 minutiga ja 2 tunni pärast.")
                == "Koosolek on 5. mail, valmis 3 minutiga ja 2 tunni pärast."
        )

        // Leaves URLs, emails, and alphanumeric identifiers untouched.
        #expect(
            EstonianSpeechNormalizer.normalize("Saatsin T3 Code lingi aadressile sarah@acme.dev.")
                == "Saatsin T3 Code lingi aadressile sarah@acme.dev."
        )
        // Only runs for Estonian, never alters English text.
        #expect(VoiceReplyCodec.prepareForSpeech("Meeting at 3:00 PM ($49.99).", languageCode: "en") == "Meeting at 3:00 PM ($49.99).")
    }

    @Test func requestEncodesOptionalPreviousAndNextTextContext() throws {
        let req = try VoiceReplyCodec.request(
            text: "Second sentence.",
            settings: VoiceReplySettings(),
            languageCode: "en",
            previousText: "First sentence.",
            nextText: "Third sentence.",
            apiKey: "secret"
        )
        let body = try #require(req.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["text"] as? String == "Second sentence.")
        #expect(json["previous_text"] as? String == "First sentence.")
        #expect(json["next_text"] as? String == "Third sentence.")
    }
}
