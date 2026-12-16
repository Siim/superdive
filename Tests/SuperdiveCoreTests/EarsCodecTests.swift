import Foundation
import Testing
@testable import SuperdiveCore

/// Fixtures follow the ElevenLabs realtime speech-to-text AsyncAPI schema (`/v1/speech-to-text/realtime`).
@Suite struct EarsCodecTests {
    // MARK: Server messages

    @Test func decodesSessionStarted() {
        let json = """
        {"message_type":"session_started","session_id":"0b8f5c1e2d","config":{"sample_rate":16000,
         "audio_format":"pcm_16000","language_code":"en","commit_strategy":"vad","vad_silence_threshold_secs":0.5,
         "vad_threshold":0.4,"min_speech_duration_ms":100,"min_silence_duration_ms":100,"model_id":"scribe_v3_live",
         "enable_logging":true,"include_timestamps":false,"include_language_detection":false,
         "keyterms":["Safari","Superscribe"],"no_verbatim":false}}
        """
        #expect(ScribeCodec.decode(json) == .started)
    }

    @Test func decodesPartialAndCommitted() {
        #expect(ScribeCodec.decode(#"{"message_type":"partial_transcript","text":"open saf"}"#) == .partial("open saf"))
        #expect(ScribeCodec.decode(#"{"message_type":"partial_transcript","text":""}"#) == .partial(""))
        #expect(ScribeCodec.decode(#"{"message_type":"committed_transcript","text":"Open Safari."}"#)
            == .committed("Open Safari."))
        // Diarized sessions add a segment index; it is ignored.
        #expect(ScribeCodec.decode(#"{"message_type":"committed_transcript","text":"Hi.","segment_index":3}"#)
            == .committed("Hi."))
    }

    @Test func decodesCommittedWithTimestamps() {
        let json = """
        {"message_type":"committed_transcript_with_timestamps","text":"Open Safari","language_code":"en","words":[
          {"text":"Open","start":0.12,"end":0.4,"type":"word","logprob":-0.02,"characters":["O","p","e","n"]},
          {"text":" ","start":0.4,"end":0.45,"type":"spacing","logprob":0},
          {"text":"Safari","start":0.45,"end":0.9,"type":"word","speaker_id":"speaker_0","logprob":-0.1}]}
        """
        #expect(ScribeCodec.decode(json) == .committedWords("Open Safari", [
            ScribeWord(text: "Open", start: 0.12, end: 0.4, type: "word"),
            ScribeWord(text: " ", start: 0.4, end: 0.45, type: "spacing"),
            ScribeWord(text: "Safari", start: 0.45, end: 0.9, type: "word"),
        ]))
        #expect(ScribeCodec.decode(#"{"message_type":"committed_transcript_with_timestamps","text":"x","language_code":null,"words":null}"#)
            == .committedWords("x", []))
    }

    @Test(arguments: ScribeErrorKind.allCases.filter { $0 != .connection })
    func decodesEveryErrorType(kind: ScribeErrorKind) {
        let json = #"{"message_type":"\#(kind.rawValue)","error":"details here"}"#
        #expect(ScribeCodec.decode(json) == .error(kind, "details here"))
    }

    @Test func decodesInvalidRequestWithChannel() {
        let json = #"{"message_type":"invalid_request","error":"bad commit_strategy","channel_index":null}"#
        #expect(ScribeCodec.decode(json) == .error(.invalidRequest, "bad commit_strategy"))
    }

    @Test func decodesWarningsAndKeytermRejections() {
        #expect(ScribeCodec.decode(#"{"message_type":"warning","warning":"audio clipped"}"#) == .warning("audio clipped"))
        let rejected = #"{"message_type":"keyterms_update_rejected","reason":"too_many_terms","detail":"max 100"}"#
        #expect(ScribeCodec.decode(rejected) == .warning("Keyterms rejected (too_many_terms): max 100"))
    }

    @Test(arguments: [
        #"{"message_type":"keyterms_updated","keyterm_count":12}"#,
        #"{"message_type":"diarized_transcript","segment_index":0,"text":"Hi","words":[]}"#,
        #"{"message_type":"speakers_merged","from_speaker_id":"speaker_1","to_speaker_id":"speaker_0"}"#,
        #"{"message_type":"speaker_names","speaker_names":{"speaker_0":"Anna"}}"#,
        #"{"message_type":"committed_transcript_entities","text":"Hi","entities":[]}"#,
        #"{"message_type":"redacted_transcript","text":"Hi Anna","redacted_text":"Hi {NAME_0}"}"#,
        #"{"message_type":"edited_transcript","text":"Hi","edited_text":"Hello"}"#,
        #"{"message_type":"brand_new_thing","text":"?"}"#,
        #"{"text":"no type"}"#,
        #"{"message_type":"connection","error":"not a server type"}"#,
        "not json",
        "",
        "[1,2,3]",
    ])
    func ignoresMessagesSuperdiveDoesNotUse(json: String) {
        #expect(ScribeCodec.decode(json) == nil)
    }

    // MARK: Client messages

    private func object(_ text: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func encodesAudioChunk() throws {
        let pcm = Data([0x01, 0x00, 0xFF, 0x7F, 0x00, 0x80])
        let message = try object(ScribeCodec.audioChunk(pcm))
        #expect(message["message_type"] as? String == "input_audio_chunk")
        #expect(message["audio_base_64"] as? String == pcm.base64EncodedString())
        #expect(message["commit"] as? Bool == false)
        #expect(message["sample_rate"] as? Int == 16_000)
        #expect(message.count == 4)
        #expect(ScribeCodec.audioChunk(pcm)
            == #"{"message_type":"input_audio_chunk","audio_base_64":"AQD/fwCA","commit":false,"sample_rate":16000}"#)
    }

    @Test func encodesCommitChunk() throws {
        let message = try object(ScribeCodec.commitChunk())
        #expect(message["message_type"] as? String == "input_audio_chunk")
        #expect(message["audio_base_64"] as? String == "")
        #expect(message["commit"] as? Bool == true)
        #expect(message["sample_rate"] as? Int == 16_000)
    }

    @Test func encodesKeytermUpdate() throws {
        let message = try object(ScribeCodec.updateKeyterms(["Safari", " Final  Cut Pro ", "safari"]))
        #expect(message["message_type"] as? String == "update_keyterms")
        #expect(message["keyterms"] as? [String] == ["Safari", "Final Cut Pro"])
    }

    // MARK: URL

    private func query(_ url: URL) throws -> [URLQueryItem] {
        try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    }

    @Test func buildsDefaultURL() throws {
        let url = ScribeCodec.url(for: ScribeConfig())
        #expect(url.absoluteString == "wss://api.elevenlabs.io/v1/speech-to-text/realtime?model_id=scribe_v3_live"
            + "&audio_format=pcm_16000&commit_strategy=vad&vad_silence_threshold_secs=0.5")
    }

    @Test func buildsTurnPredictionURLWithLanguageTimestampsAndKeyterms() throws {
        let config = ScribeConfig(commitStrategy: .turnPrediction, vadSilenceThresholdSecs: 1, languageCode: "et",
                                  keyterms: ["Safari", "Final Cut Pro", "C++ & Rust", "Tallinn=home", "Müük"],
                                  includeTimestamps: true)
        let url = ScribeCodec.url(for: config)
        let items = try query(url)
        #expect(items.map(\.name) == ["model_id", "audio_format", "commit_strategy", "vad_silence_threshold_secs",
                                      "language_code", "include_timestamps",
                                      "keyterms", "keyterms", "keyterms", "keyterms", "keyterms"])
        #expect(items.first { $0.name == "commit_strategy" }?.value == "turn_prediction")
        #expect(items.first { $0.name == "vad_silence_threshold_secs" }?.value == "1")
        #expect(items.first { $0.name == "language_code" }?.value == "et")
        #expect(items.filter { $0.name == "keyterms" }.map(\.value)
            == ["Safari", "Final Cut Pro", "C++ & Rust", "Tallinn=home", "Müük"])
        // Reserved characters are percent-encoded so a `+` is never read as a space.
        let raw = try #require(url.query(percentEncoded: true))
        #expect(raw.contains("keyterms=Final%20Cut%20Pro"))
        #expect(raw.contains("keyterms=C%2B%2B%20%26%20Rust"))
        #expect(raw.contains("keyterms=Tallinn%3Dhome"))
        #expect(raw.contains("keyterms=M%C3%BC%C3%BCk"))
    }

    @Test func manualCommitOmitsVADAndThresholdIsClamped() throws {
        let manual = try query(ScribeCodec.url(for: ScribeConfig(commitStrategy: .manual)))
        #expect(!manual.contains { $0.name == "vad_silence_threshold_secs" })
        let low = try query(ScribeCodec.url(for: ScribeConfig(vadSilenceThresholdSecs: 0.01)))
        #expect(low.first { $0.name == "vad_silence_threshold_secs" }?.value == "0.192")
        let high = try query(ScribeCodec.url(for: ScribeConfig(vadSilenceThresholdSecs: 9)))
        #expect(high.first { $0.name == "vad_silence_threshold_secs" }?.value == "3")
        let blankLanguage = try query(ScribeCodec.url(for: ScribeConfig(languageCode: "  ")))
        #expect(!blankLanguage.contains { $0.name == "language_code" })
    }

    @Test func v3LiveAutoLanguageEmitsMultilangModeWithoutLanguageParams() throws {
        let config = ScribeConfig.openMic(model: ScribeConfig.v3LiveModel, languageCode: nil, secondaryLanguages: ["en"])
        #expect(config.languageCode == nil)
        #expect(config.secondaryLanguages.isEmpty)
        #expect(config.multilangMode)

        let url = ScribeCodec.url(for: config)
        let items = try query(url)
        #expect(items.first { $0.name == "multilang_mode" }?.value == "true")
        #expect(!items.contains { $0.name == "language_code" })
        #expect(!items.contains { $0.name == "secondary_languages" })

        // Direct config with nil languageCode still omits secondary_languages.
        let direct = ScribeConfig(model: ScribeConfig.v3LiveModel, languageCode: nil,
                                  secondaryLanguages: ["en"], multilangMode: true)
        let directItems = try query(ScribeCodec.url(for: direct))
        #expect(directItems.first { $0.name == "multilang_mode" }?.value == "true")
        #expect(!directItems.contains { $0.name == "secondary_languages" })

        // Explicit multilangMode override is honored on scribe_v3_live.
        let explicitOff = ScribeConfig.openMic(model: ScribeConfig.v3LiveModel, languageCode: nil, multilangMode: false)
        #expect(!explicitOff.multilangMode)
        let explicitOffItems = try query(ScribeCodec.url(for: explicitOff))
        #expect(!explicitOffItems.contains { $0.name == "multilang_mode" })
    }

    @Test func v3LivePrimaryWithSecondaryLanguagesCleansDeduplicatesCapsAndOmitsMultilangMode() throws {
        let config = ScribeConfig.openMic(
            model: ScribeConfig.v3LiveModel,
            languageCode: "et",
            secondaryLanguages: ["en", "et", "EN", ""]
        )
        #expect(config.languageCode == "et")
        #expect(!config.multilangMode)

        let url = ScribeCodec.url(for: config)
        let raw = try #require(url.query(percentEncoded: true))
        #expect(raw.contains("language_code=et&secondary_languages=en"))
        let items = try query(url)
        #expect(items.filter { $0.name == "secondary_languages" }.map(\.value) == ["en"])
        #expect(!items.contains { $0.name == "multilang_mode" })

        // Trimming, lowercasing, order preservation, primary exclusion, and cap at 5.
        let capped = ScribeConfig.openMic(
            model: ScribeConfig.v3LiveModel,
            languageCode: "ET",
            secondaryLanguages: [" en ", "et", "EN", "", "de", "FR", "es", "fi", "sv", "it"]
        )
        let cappedItems = try query(ScribeCodec.url(for: capped))
        #expect(cappedItems.filter { $0.name == "secondary_languages" }.map(\.value)
            == ["en", "de", "fr", "es", "fi"])
        #expect(cappedItems.filter { $0.name == "secondary_languages" }.count == ScribeConfig.maxSecondaryLanguages)

        // Explicit multilangMode: true alongside a primary language is honored on scribe_v3_live.
        let explicitOn = ScribeConfig.openMic(
            model: ScribeConfig.v3LiveModel,
            languageCode: "et",
            secondaryLanguages: ["en"],
            multilangMode: true
        )
        #expect(explicitOn.multilangMode)
        let explicitOnItems = try query(ScribeCodec.url(for: explicitOn))
        #expect(explicitOnItems.first { $0.name == "multilang_mode" }?.value == "true")
    }

    @Test func scribeV2RealtimeNeverEmitsMultilangModeOrSecondaryLanguages() throws {
        let autoConfig = ScribeConfig.openMic(
            model: "scribe_v2_realtime",
            languageCode: nil,
            secondaryLanguages: ["en"],
            multilangMode: true
        )
        #expect(!autoConfig.multilangMode)
        #expect(autoConfig.secondaryLanguages.isEmpty)
        let autoItems = try query(ScribeCodec.url(for: autoConfig))
        #expect(!autoItems.contains { $0.name == "multilang_mode" })
        #expect(!autoItems.contains { $0.name == "secondary_languages" })

        let bilingualConfig = ScribeConfig.openMic(
            model: "scribe_v2_realtime",
            languageCode: "et",
            secondaryLanguages: ["en"],
            multilangMode: true
        )
        #expect(!bilingualConfig.multilangMode)
        #expect(bilingualConfig.secondaryLanguages.isEmpty)
        let bilingualItems = try query(ScribeCodec.url(for: bilingualConfig))
        #expect(bilingualItems.first { $0.name == "language_code" }?.value == "et")
        #expect(!bilingualItems.contains { $0.name == "multilang_mode" })
        #expect(!bilingualItems.contains { $0.name == "secondary_languages" })

        // Even a directly constructed v2 config with both flags set never emits them in the URL.
        let direct = ScribeConfig(
            model: "scribe_v2_realtime",
            languageCode: "et",
            secondaryLanguages: ["en", "de"],
            multilangMode: true
        )
        let directItems = try query(ScribeCodec.url(for: direct))
        #expect(directItems.first { $0.name == "language_code" }?.value == "et")
        #expect(!directItems.contains { $0.name == "multilang_mode" })
        #expect(!directItems.contains { $0.name == "secondary_languages" })
    }

    @Test func keytermsAreCleanedAndCapped() {
        #expect(ScribeCodec.keyterms(["  Safari ", "SAFARI", "", "   ", "<Notes>", "a b c d e", "a b c d e f",
                                      String(repeating: "x", count: 51), String(repeating: "y", count: 50)])
            == ["Safari", "Notes", "a b c d e", String(repeating: "y", count: 50)])

        let many = (0..<150).map { "App\($0)" }
        let capped = ScribeCodec.keyterms(many)
        #expect(capped.count == ScribeCodec.maxKeyterms)
        #expect(capped.first == "App0")

        // 40 terms of 30 characters is 1200: only 33 fit in 1000 characters.
        let long = (0..<40).map { String(format: "%02d", $0) + String(repeating: "k", count: 28) }
        let fitted = ScribeCodec.keyterms(long)
        #expect(fitted.count == 33)
        #expect(fitted.reduce(0) { $0 + $1.count } <= ScribeCodec.maxKeytermCharactersTotal)
        // A short term after the budget is nearly spent still fits.
        #expect(ScribeCodec.keyterms(long + ["Mail"]).last == "Mail")
    }

    @Test func speechKeytermsPutsSuperdiveFirstAndStripsChannelSuffixes() {
        #expect(ScribeCodec.speechKeyterms(apps: []) == ["Superdive"])

        let cleaned = ScribeCodec.speechKeyterms(apps: [
            "T3 Code (Nightly)",
            "t3 code (beta)",
            "Firefox (Beta)",
            "Chrome (Canary)",
            "Zed (Preview)",
            "Cursor (Dev)",
            "Nova (Alpha)",
            "Code (Insiders)",
            "Edge (Insider)",
            "Portal (Staging)",
            "Warp (Beta 2)",
            "Superdive",
            "Notes (Work)",
            "App (2025)",
            "One Two Three Four Five (Nightly)",
            "<Slack>",
        ])
        #expect(cleaned == [
            "Superdive",
            "T3 Code",
            "Firefox",
            "Chrome",
            "Zed",
            "Cursor",
            "Nova",
            "Code",
            "Edge",
            "Portal",
            "Warp",
            "Notes (Work)",
            "App (2025)",
            "One Two Three Four Five",
            "Slack",
        ])

        #expect(ScribeCodec.speechKeyterms(apps: ["Safari"], extra: ["Superdive", "Tallinn"])
            == ["Superdive", "Tallinn", "Safari"])
        #expect(ScribeCodec.stripChannelSuffix("(Nightly)") == "(Nightly)")
    }

    @Test func speechKeytermsKeepsSuperdiveAndT3CodeWithinBudgetAcross140PlusApps() {
        let running = ["Finder", "Safari", "Google Chrome"]
        let userApps = [
            "Alacritty", "Alfred 5", "Amazon Kindle", "Antigravity", "Blender", "CapCut", "ChatGPT", "Claude",
            "Cursor", "Discord", "Docker", "Exodus", "Ghostty", "Gqrx", "Hex Fiend", "Hidden Bar", "iTerm",
            "Kite", "Krita", "Linear", "LuLu", "MachOView", "MeetingBar", "Microsoft Excel", "Microsoft Teams",
            "MongoDB Compass", "Notion", "OBS", "Ollama", "Postman", "Ray", "reMarkable", "SF Symbols",
            "Sketch", "Skim", "Slack", "Sloth", "Sourcetree", "SpaceWalker", "Spotify", "Stats", "Superdive",
            "Superscribe", "Superscribe 2", "Superscribe Lite", "T3 Code (Nightly)", "Telegram", "Telephone",
            "TestFlight", "TigerVNC", "UTM", "VNC Viewer", "VoxClip", "WinBox", "Xcode", "zoom.us",
        ]
        let stockSystemApps = [
            "Activity Monitor", "AirPort Utility", "App Store", "Audio MIDI Setup", "Automator",
            "Bluetooth File Exchange", "Books", "Calculator", "Calendar", "Chess", "Clock", "ColorSync Utility",
            "Console", "Contacts", "Dictionary", "Digital Color Meter", "Disk Utility", "FaceTime", "FindMy",
            "Font Book", "Freeform", "Games", "Grapher", "Home", "Image Capture", "Image Playground",
            "iPhone Mirroring", "Journal", "Launchpad", "Magnifier", "Mail", "Maps", "Messages",
            "Migration Assistant", "Mission Control", "Music", "News", "Notes", "Passwords", "Phone",
            "Photo Booth", "Photos", "Podcasts", "Preview", "Print Center", "QuickTime Player", "Reminders",
            "Screen Sharing", "Screenshot", "Script Editor", "Shortcuts", "Siri", "Stickies", "Stocks",
            "System Information", "System Settings", "Terminal", "TextEdit", "Time Machine", "Tips", "TV",
            "VoiceMemos", "VoiceOver Utility", "Weather",
        ] + (1...25).map { "System Utility \($0)" }

        let catalog = running + userApps + stockSystemApps
        #expect(catalog.count >= 140)

        let terms = ScribeCodec.speechKeyterms(apps: catalog)
        let totalChars = terms.reduce(0) { $0 + $1.count }

        #expect(terms.first == "Superdive")
        #expect(terms.contains("T3 Code"))
        #expect(!terms.contains("T3 Code (Nightly)"))
        #expect(terms.contains("Spotify"))
        #expect(terms.contains("Telegram"))
        #expect(terms.contains("Xcode"))
        #expect(terms.count <= ScribeCodec.maxKeyterms)
        #expect(totalChars <= ScribeCodec.maxKeytermCharactersTotal)
        #expect(Set(terms.map { $0.lowercased() }).count == terms.count)
    }

    // MARK: Errors

    @Test func mapsAuthQuotaAndRateErrors() {
        #expect(ScribeErrorKind.auth.userError() == .scribe("ElevenLabs rejected the API key. Check it in Settings."))
        #expect(ScribeErrorKind.quotaExceeded.userError() == .scribe("Your ElevenLabs quota is used up."))
        #expect(ScribeErrorKind.rateLimited.userError()
            == .scribe("ElevenLabs is rate-limiting this key. Try again in a moment."))
        #expect(ScribeCodec.error(.invalidRequest, message: "commit_strategy turn_prediction\nunsupported")
            == .scribe("ElevenLabs invalid_request: commit_strategy turn_prediction unsupported"))
        #expect(ScribeCodec.errorKind(httpStatus: 401) == .auth)
        #expect(ScribeCodec.errorKind(httpStatus: 403) == .auth)
        #expect(ScribeCodec.errorKind(httpStatus: 402) == .quotaExceeded)
        #expect(ScribeCodec.errorKind(httpStatus: 429) == .rateLimited)
        #expect(ScribeCodec.errorKind(httpStatus: 503) == .connection)
        #expect(ScribeErrorKind.auth.needsUser && !ScribeErrorKind.auth.isTransient)
        #expect(ScribeErrorKind.connection.isTransient && !ScribeErrorKind.connection.needsUser)
        #expect(!ScribeErrorKind.rateLimited.isTransient)
    }

    @Test func longServerDetailIsClipped() {
        guard case .scribe(let message) = ScribeErrorKind.input.userError(detail: String(repeating: "z", count: 500))
        else { Issue.record("not a scribe error"); return }
        #expect(message.count < 200)
        #expect(message.hasSuffix("…"))
    }
}
