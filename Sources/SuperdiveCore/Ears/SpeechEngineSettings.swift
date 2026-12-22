import Foundation

/// Which speech-to-text engine Superdive uses for microphone (and dictation) audio.
public enum SpeechEngine: String, Codable, CaseIterable, Sendable {
    case elevenLabs
    case local

    public var label: String {
        switch self {
        case .elevenLabs: "ElevenLabs Scribe (Cloud)"
        case .local: "On-Device (Offline, Free)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .elevenLabs: "ElevenLabs Cloud"
        case .local: "On-Device (Offline)"
        }
    }

    public var summary: String {
        switch self {
        case .elevenLabs:
            "Cloud streaming transcription with multilingual code-switching and keyterm biasing (requires an ElevenLabs API key)."
        case .local:
            "Turns speech into text on your Mac: no audio leaves it and no ElevenLabs key is needed. Dictation works offline. Voice commands still use Jev and your Brain, which get the text."
        }
    }
}

/// Normalizes ISO 639-1, BCP-47 (e.g. `en-US`, `et-EE`), and ISO 639-3 speech language codes to
/// the ISO 639-3 tags used by on-device speech model manifests.
public enum LocalSpeechLanguageMap: Sendable {
    private static let codeMap: [String: String] = [
        "en": "eng", "eng": "eng",
        "et": "est", "est": "est",
        "fr": "fra", "fra": "fra", "fre": "fra",
        "de": "deu", "deu": "deu", "ger": "deu",
        "es": "spa", "spa": "spa",
        "it": "ita", "ita": "ita",
        "nl": "nld", "nld": "nld", "dut": "nld",
        "pt": "por", "por": "por",
        "sv": "swe", "swe": "swe",
        "ru": "rus", "rus": "rus",
        "ar": "ara", "ara": "ara",
        "id": "ind", "ind": "ind",
        "ja": "jpn", "jpn": "jpn",
        "th": "tha", "tha": "tha",
        "vi": "vie", "vie": "vie",
        "zh": "zho", "zho": "zho", "chi": "zho",
    ]

    private static let displayNames: [String: String] = [
        "eng": "English",
        "est": "Estonian",
        "fra": "French",
        "deu": "German",
        "spa": "Spanish",
        "ita": "Italian",
        "nld": "Dutch",
        "por": "Portuguese",
        "swe": "Swedish",
        "rus": "Russian",
        "ara": "Arabic",
        "ind": "Indonesian",
        "jpn": "Japanese",
        "tha": "Thai",
        "vie": "Vietnamese",
        "zho": "Chinese",
    ]

    /// Normalizes a BCP-47, ISO 639-1, or ISO 639-3 code to ISO 639-3. Returns `nil` for `nil`,
    /// empty strings, and `"auto"`.
    public static func iso639_3(for code: String?) -> String? {
        guard let raw = code?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lowered = raw.lowercased()
        if lowered == "auto" {
            return nil
        }
        let base = lowered.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? lowered
        if base.isEmpty || base == "auto" {
            return nil
        }
        if let mapped = codeMap[base] {
            return mapped
        }
        if base.count == 3 && base.allSatisfy({ $0.isASCII && $0.isLetter }) {
            return base
        }
        return nil
    }

    /// Human-readable English display name for an ISO 639-3 (or ISO 639-1) language code.
    public static func displayName(for iso639_3: String) -> String {
        let normalized = Self.iso639_3(for: iso639_3) ?? iso639_3.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let known = displayNames[normalized] {
            return known
        }
        if !normalized.isEmpty, let localized = Locale(identifier: "en").localizedString(forLanguageCode: normalized) {
            return localized
        }
        return iso639_3.uppercased()
    }
}

/// One downloadable on-device streaming speech model: its ID, supported ISO 639-3 languages,
/// license/attribution metadata, and SHA-256 verified ONNX + tokens files.
public struct LocalSpeechModelDescriptor: Codable, Identifiable, Equatable, Sendable {
    public struct File: Codable, Equatable, Sendable {
        public let name: String
        public let url: URL
        public let sha256: String
        public let bytes: Int64

        public init(name: String, url: URL, sha256: String, bytes: Int64) {
            self.name = name
            self.url = url
            self.sha256 = sha256
            self.bytes = bytes
        }
    }

    public static let defaultEnglishModelID = "kroko-en-2025-08-06"
    public static let estonianEnglishModelID = "taltech-et-en-large-int8-2026-08-10"

    public let id: String
    public let name: String
    public let languages: [String]
    public let engine: String
    public let license: String
    public let attribution: String
    public let files: [File]
    /// Original publisher page for models not hosted by Superdive/Superscribe.
    public var source: String? = nil
    /// `"third-party"` when files download directly from the original publisher.
    public var hosting: String? = nil

    public init(
        id: String,
        name: String,
        languages: [String],
        engine: String,
        license: String,
        attribution: String,
        files: [File],
        source: String? = nil,
        hosting: String? = nil
    ) {
        self.id = id
        self.name = name
        self.languages = languages
        self.engine = engine
        self.license = license
        self.attribution = attribution
        self.files = files
        self.source = source
        self.hosting = hosting
    }

    public var totalBytes: Int64 {
        files.reduce(0) { $0 + $1.bytes }
    }

    public var isThirdParty: Bool {
        hosting == "third-party"
    }

    public var downloadHost: String {
        files.first?.url.host ?? "the publisher"
    }

    public var sizeLabel: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }

    public func file(named name: String) -> File? {
        files.first { $0.name == name }
    }

    /// Whether this model recognizes `languageCode` (ISO 639-1, BCP-47, or ISO 639-3).
    /// Bilingual Estonian-English models (`et-en`) match both `"est"` and `"eng"`.
    public func supports(languageCode: String?) -> Bool {
        guard let normalized = LocalSpeechLanguageMap.iso639_3(for: languageCode) else {
            return false
        }
        if languages.contains(normalized) {
            return true
        }
        if normalized == "eng", id.contains("et-en") {
            return true
        }
        return false
    }

    /// Selects the best model from `catalog` for the requested primary/secondary languages and
    /// optional explicit model override, optionally restricted to `installedIDs`.
    public static func preferredModel(
        forLanguage primary: String?,
        secondary: String?,
        preferredModelID: String?,
        in catalog: [LocalSpeechModelDescriptor],
        installedIDs: Set<String>? = nil
    ) -> LocalSpeechModelDescriptor? {
        let candidates: [LocalSpeechModelDescriptor]
        if let installedIDs {
            candidates = catalog.filter { installedIDs.contains($0.id) }
        } else {
            candidates = catalog
        }
        guard !candidates.isEmpty else { return nil }

        // 1. Explicit model override takes precedence when available (and installed, if filtered).
        if let overrideID = preferredModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overrideID.isEmpty,
           let match = candidates.first(where: { $0.id == overrideID }) {
            return match
        }

        let primaryISO = LocalSpeechLanguageMap.iso639_3(for: primary)
        let secondaryISO = LocalSpeechLanguageMap.iso639_3(for: secondary)

        // 2. Estonian primary or secondary prefers the bilingual TalTech ET-EN model.
        if primaryISO == "est" || secondaryISO == "est" {
            if let estonian = candidates.first(where: { $0.id == estonianEnglishModelID })
                ?? candidates.first(where: { $0.supports(languageCode: "est") }) {
                return estonian
            }
        }

        // 3. Specific non-English primary language prefers its matching model.
        if let primaryISO, primaryISO != "eng" {
            if let match = candidates.first(where: { $0.languages.contains(primaryISO) })
                ?? candidates.first(where: { $0.supports(languageCode: primaryISO) }) {
                return match
            }
            if let secondaryISO,
               let secondaryMatch = candidates.first(where: { $0.languages.contains(secondaryISO) })
                ?? candidates.first(where: { $0.supports(languageCode: secondaryISO) }) {
                return secondaryMatch
            }
            // When selecting from installed models, fall back to another installed model rather than
            // refusing offline recognition if the user already has a model on disk.
            if installedIDs != nil {
                return candidates.first(where: { $0.id == defaultEnglishModelID })
                    ?? candidates.first(where: { $0.id == estonianEnglishModelID })
                    ?? candidates.first
            }
            return nil
        }

        // 4. Auto (`nil`) or English (`"eng"`): prefer Kroko English, then another English-capable
        // model (including bilingual TalTech ET-EN), or any installed model when filtering by installedIDs.
        if let krokoEnglish = candidates.first(where: { $0.id == defaultEnglishModelID }) {
            return krokoEnglish
        }
        if let anyEnglish = candidates.first(where: { $0.languages.contains("eng") }) {
            return anyEnglish
        }
        if let taltech = candidates.first(where: { $0.id == estonianEnglishModelID }) {
            return taltech
        }
        if let supportsEnglish = candidates.first(where: { $0.supports(languageCode: "eng") }) {
            return supportsEnglish
        }
        if installedIDs != nil {
            return candidates.first
        }
        return nil
    }

    /// Verified built-in catalog of 11 streaming Zipformer transducer models with exact SHA-256 checksums.
    /// Kroko English and TalTech Estonian & English lead the list for immediate discoverability.
    public static let builtInCatalog: [LocalSpeechModelDescriptor] = [
        LocalSpeechModelDescriptor(
            id: "kroko-en-2025-08-06",
            name: "Kroko English (community)",
            languages: ["eng"],
            engine: "sherpa-online-transducer",
            license: "CC BY-SA 4.0",
            attribution: "Kroko ASR community model by Banafo, https://huggingface.co/Banafo/Kroko-ASR",
            files: [
                .init(name: "encoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-en-2025-08-06/encoder.onnx")!, sha256: "d4881c57449d581e0770fd53fa66c2fdc6cd167d92ece7c715e603defc96d9d4", bytes: 70092599),
                .init(name: "decoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-en-2025-08-06/decoder.onnx")!, sha256: "455ba38466fce8d5a57e7db68a323b684079ca4d9e1dd93a740d9b2429aae3b1", bytes: 617488),
                .init(name: "joiner.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-en-2025-08-06/joiner.onnx")!, sha256: "d406f616736350e2a7df3e39398b78eb2fc1a2ca6973a19d3853fa3227e25b52", bytes: 336817),
                .init(name: "tokens.txt", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-en-2025-08-06/tokens.txt")!, sha256: "396dbeb5f4858875690716084f54e90d339679d0ba3e6b5b584f3d7589254d2d", bytes: 6310),
            ]
        ),
        LocalSpeechModelDescriptor(
            id: "taltech-et-en-large-int8-2026-08-10",
            name: "TalTech Estonian and English (large, int8)",
            languages: ["est"],
            engine: "sherpa-online-transducer",
            license: "MIT",
            attribution: "TalTechNLP streaming-zipformer-large.et-en, https://huggingface.co/TalTechNLP/streaming-zipformer-large.et-en",
            files: [
                .init(name: "encoder.int8.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/taltech-et-en-large-int8-2026-08-10/encoder.int8.onnx")!, sha256: "4249db3c9a9a66dc368b169cccb39088fe2f4d3f62d19907f110daea8a2d387f", bytes: 154895904),
                .init(name: "decoder.int8.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/taltech-et-en-large-int8-2026-08-10/decoder.int8.onnx")!, sha256: "75293b68a6a391f926e9c8a62680c447ba9a97e885aef7dcba0cbfa5433a6198", bytes: 796689),
                .init(name: "joiner.int8.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/taltech-et-en-large-int8-2026-08-10/joiner.int8.onnx")!, sha256: "cfa4a072813c4ae140d3604eb16f875fd13f5bbcedb32a673815dc12fa17521b", bytes: 517416),
                .init(name: "tokens.txt", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/taltech-et-en-large-int8-2026-08-10/tokens.txt")!, sha256: "cbe23ea2ef76303d874ab45ef8471b570e565b9048ab0aeda1c7adf2c663ee97", bytes: 11493),
            ]
        ),
        LocalSpeechModelDescriptor(
            id: "kroko-fr-2025-08-06",
            name: "Kroko French (community)",
            languages: ["fra"],
            engine: "sherpa-online-transducer",
            license: "CC BY-SA 4.0",
            attribution: "Kroko ASR community model by Banafo, https://huggingface.co/Banafo/Kroko-ASR",
            files: [
                .init(name: "encoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-fr-2025-08-06/encoder.onnx")!, sha256: "e02facae1daf6f1f13da67ea3ace7c722516d0868d1768d78c0580bc22cc0c5b", bytes: 70092599),
                .init(name: "decoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-fr-2025-08-06/decoder.onnx")!, sha256: "6aed547570e3ab5afc05429a017cedd3a056c16df3baa5703f02461cefa25bac", bytes: 617488),
                .init(name: "joiner.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-fr-2025-08-06/joiner.onnx")!, sha256: "a51eec759bcdcaae2614686fa2a8b57417b2d420dd55a5a5558b388d35a9b2b6", bytes: 336817),
                .init(name: "tokens.txt", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-fr-2025-08-06/tokens.txt")!, sha256: "fedfb9c844bfb2bf14171f8184863e3d617b815a8667bdd9fc9a3149fde73298", bytes: 5415),
            ]
        ),
        LocalSpeechModelDescriptor(
            id: "kroko-de-2025-08-06",
            name: "Kroko German (community)",
            languages: ["deu"],
            engine: "sherpa-online-transducer",
            license: "CC BY-SA 4.0",
            attribution: "Kroko ASR community model by Banafo, https://huggingface.co/Banafo/Kroko-ASR",
            files: [
                .init(name: "encoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-de-2025-08-06/encoder.onnx")!, sha256: "6e83993d6967ec7a3498b055b7e85ace85b5d64d1b1e8773cb29a43a11f5edb5", bytes: 70091557),
                .init(name: "decoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-de-2025-08-06/decoder.onnx")!, sha256: "94a29592b403c53fa2231b478637da1ab4abcef7f5e46e432098416a4a3ed562", bytes: 617489),
                .init(name: "joiner.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-de-2025-08-06/joiner.onnx")!, sha256: "28356bff070aea51ab1d725a3278e81d19f9300f860d3248a7014292264df15a", bytes: 336817),
                .init(name: "tokens.txt", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-de-2025-08-06/tokens.txt")!, sha256: "86e8370994ff2c01149ba8c4f8709aa93cdc18914b27a717e291e96faf39a6eb", bytes: 5606),
            ]
        ),
        LocalSpeechModelDescriptor(
            id: "kroko-es-2025-08-06",
            name: "Kroko Spanish (community)",
            languages: ["spa"],
            engine: "sherpa-online-transducer",
            license: "CC BY-SA 4.0",
            attribution: "Kroko ASR community model by Banafo, https://huggingface.co/Banafo/Kroko-ASR",
            files: [
                .init(name: "encoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-es-2025-08-06/encoder.onnx")!, sha256: "2d9f5ef87d1a5257f8a6687e21501c56f3aa2fcbfcfab9364dcc4ce4e06ae81b", bytes: 154878102),
                .init(name: "decoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-es-2025-08-06/decoder.onnx")!, sha256: "d4ce176b94b25f7acc88717bc3f704fcf5d6e131aaac2e0cabab3885541181ee", bytes: 617488),
                .init(name: "joiner.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-es-2025-08-06/joiner.onnx")!, sha256: "dae35df88d676e320fcdb99217328e66dcf722bf11b0f2459e14ddb5b982ded5", bytes: 336817),
                .init(name: "tokens.txt", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-es-2025-08-06/tokens.txt")!, sha256: "1be5e0a58e05d06d327df4c6b7b5e4f8aba01da6981eb016fcaceafc6a56680f", bytes: 6385),
            ]
        ),
        LocalSpeechModelDescriptor(
            id: "kroko-it-2025-08-06",
            name: "Kroko Italian (community)",
            languages: ["ita"],
            engine: "sherpa-online-transducer",
            license: "CC BY-SA 4.0",
            attribution: "Kroko ASR community model by Banafo, https://huggingface.co/Banafo/Kroko-ASR (unpacked with tools/asr-models/kroko_unpack.py)",
            files: [
                .init(name: "encoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-it-2025-08-06/encoder.onnx")!, sha256: "81c436e4f1cc381276859c858e3e881e382d0e0ca77a21bea1fde74c1275f6b2", bytes: 154878660),
                .init(name: "decoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-it-2025-08-06/decoder.onnx")!, sha256: "f9c8093a12cb93b14e82f9205f1c4f57cb19143e0cca0079c6770c717611961c", bytes: 617488),
                .init(name: "joiner.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-it-2025-08-06/joiner.onnx")!, sha256: "3056ae55986ba4fb6203599baaeebb5f7eeb776798c3146df3bf76a198d172a9", bytes: 336817),
                .init(name: "tokens.txt", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-it-2025-08-06/tokens.txt")!, sha256: "6c1ce19563e9fa59cc05ad921ccc31106497c1e2895346e2aa3fa936a103ed39", bytes: 6107),
            ]
        ),
        LocalSpeechModelDescriptor(
            id: "kroko-nl-2025-08-06",
            name: "Kroko Dutch (community)",
            languages: ["nld"],
            engine: "sherpa-online-transducer",
            license: "CC BY-SA 4.0",
            attribution: "Kroko ASR community model by Banafo, https://huggingface.co/Banafo/Kroko-ASR (unpacked with tools/asr-models/kroko_unpack.py)",
            files: [
                .init(name: "encoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-nl-2025-08-06/encoder.onnx")!, sha256: "200616faee86985fee53f16073f8aa2b745988ef7a1dc7825271c464193d0266", bytes: 154878660),
                .init(name: "decoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-nl-2025-08-06/decoder.onnx")!, sha256: "e5f8003008d4f00b52f0f16fb76544218957115e2b12a6397a89ec6bfe0e21f9", bytes: 617488),
                .init(name: "joiner.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-nl-2025-08-06/joiner.onnx")!, sha256: "4813be19995e1188b4b144e69ecb23d2e26e47f7d21b263443e647d8d7edc156", bytes: 336817),
                .init(name: "tokens.txt", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-nl-2025-08-06/tokens.txt")!, sha256: "157f0d8363aa1d179eebbe5948db07d19f56711328ba0561376e87d5cb68ee9e", bytes: 6241),
            ]
        ),
        LocalSpeechModelDescriptor(
            id: "kroko-pt-2025-08-06",
            name: "Kroko Portuguese (community)",
            languages: ["por"],
            engine: "sherpa-online-transducer",
            license: "CC BY-SA 4.0",
            attribution: "Kroko ASR community model by Banafo, https://huggingface.co/Banafo/Kroko-ASR (unpacked with tools/asr-models/kroko_unpack.py)",
            files: [
                .init(name: "encoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-pt-2025-08-06/encoder.onnx")!, sha256: "336b9a62fd37d8b94855fcbe0414000aa5f1bd75d4cb907e112bd6b7ef97c52e", bytes: 154878660),
                .init(name: "decoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-pt-2025-08-06/decoder.onnx")!, sha256: "2380832dbb1867779a550aea3948776d6a53ffa1cccd075bb7592ebaf21b7638", bytes: 617488),
                .init(name: "joiner.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-pt-2025-08-06/joiner.onnx")!, sha256: "de7afbc23e7e55af7fed85780690b8f883c62b881fe14d546d9677151581962f", bytes: 336817),
                .init(name: "tokens.txt", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-pt-2025-08-06/tokens.txt")!, sha256: "e9b9b588c138558388c9a53385007082f58130a0ceddce8df6a4aed032162b3f", bytes: 6235),
            ]
        ),
        LocalSpeechModelDescriptor(
            id: "kroko-sv-2025-08-06",
            name: "Kroko Swedish (community)",
            languages: ["swe"],
            engine: "sherpa-online-transducer",
            license: "CC BY-SA 4.0",
            attribution: "Kroko ASR community model by Banafo, https://huggingface.co/Banafo/Kroko-ASR (unpacked with tools/asr-models/kroko_unpack.py)",
            files: [
                .init(name: "encoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-sv-2025-08-06/encoder.onnx")!, sha256: "60c367201c16f6a8f3fbd7edcf86c2bf59e71455a841fdaacbaf5ea6767273b0", bytes: 154877618),
                .init(name: "decoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-sv-2025-08-06/decoder.onnx")!, sha256: "3424e0908f578d0fd6a1911e73e0d6fc4ef430b8892389d1c49768b5ee75ead1", bytes: 617488),
                .init(name: "joiner.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-sv-2025-08-06/joiner.onnx")!, sha256: "194e38c970ca06743439b101b7dcb4b45b4e215d7b6dbc9419f4a1c557286413", bytes: 336817),
                .init(name: "tokens.txt", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/kroko-sv-2025-08-06/tokens.txt")!, sha256: "d6b161d3547eaae1927ddba4af83c117f27ae3efff685850c0c50b538b5a5781", bytes: 5706),
            ]
        ),
        LocalSpeechModelDescriptor(
            id: "vosk-ru-small-int8-2025-08-16",
            name: "Vosk Russian small",
            languages: ["rus"],
            engine: "sherpa-online-transducer",
            license: "Apache 2.0",
            attribution: "Vosk small streaming Russian model by Alpha Cephei, https://huggingface.co/alphacep/vosk-model-small-streaming-ru, exported for sherpa-onnx by csukuangfj",
            files: [
                .init(name: "encoder.int8.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/vosk-ru-small-int8-2025-08-16/encoder.int8.onnx")!, sha256: "e0db705e94ec35d803b1df4f40cda23d064e1142977c80ab288430b109777a9d", bytes: 26214060),
                .init(name: "decoder.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/vosk-ru-small-int8-2025-08-16/decoder.onnx")!, sha256: "89b3088a9e20e1ef7f2e85ce1a3478afe6a9c4ac57369cabcc4beb8e95328ea0", bytes: 2093080),
                .init(name: "joiner.int8.onnx", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/vosk-ru-small-int8-2025-08-16/joiner.int8.onnx")!, sha256: "b55784b071ab7512eab4c7c44e4f5478284ef33c83562cc6a249b972515a31e5", bytes: 259417),
                .init(name: "tokens.txt", url: URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/vosk-ru-small-int8-2025-08-16/tokens.txt")!, sha256: "93bbbc0bae6b78c0bbb743d4aa9fded3bb5ff3aac5f0200e3a769a5a05e0fdf6", bytes: 6388),
            ]
        ),
        LocalSpeechModelDescriptor(
            id: "pcstarling-multilingual-int8-2025-02-10",
            name: "PengChengStarling multilingual (Russian, Arabic, Indonesian, Japanese, Thai, Vietnamese, Chinese)",
            languages: ["rus", "ara", "ind", "jpn", "tha", "vie", "zho"],
            engine: "sherpa-online-transducer",
            license: "Not stated by the publisher",
            attribution: "PengChengStarling streaming Zipformer, https://github.com/yangb05/PengChengStarling, exported for sherpa-onnx by csukuangfj",
            files: [
                .init(name: "encoder-epoch-75-avg-11-chunk-16-left-128.int8.onnx", url: URL(string: "https://huggingface.co/csukuangfj/sherpa-onnx-streaming-zipformer-ar_en_id_ja_ru_th_vi_zh-2025-02-10/resolve/main/encoder-epoch-75-avg-11-chunk-16-left-128.int8.onnx")!, sha256: "f9001ed7a9e46d0294438c1a30cd7c72d1cc4bdd4e7880edbcda36f67081e32e", bytes: 296583597),
                .init(name: "decoder-epoch-75-avg-11-chunk-16-left-128.onnx", url: URL(string: "https://huggingface.co/csukuangfj/sherpa-onnx-streaming-zipformer-ar_en_id_ja_ru_th_vi_zh-2025-02-10/resolve/main/decoder-epoch-75-avg-11-chunk-16-left-128.onnx")!, sha256: "7ebc63f34b21c8efb4a41a5a2eee7fe1448829ce0230ecc5369e67fc14d90d48", bytes: 33837085),
                .init(name: "joiner-epoch-75-avg-11-chunk-16-left-128.int8.onnx", url: URL(string: "https://huggingface.co/csukuangfj/sherpa-onnx-streaming-zipformer-ar_en_id_ja_ru_th_vi_zh-2025-02-10/resolve/main/joiner-epoch-75-avg-11-chunk-16-left-128.int8.onnx")!, sha256: "db88e3172323551abaa99b91b18fb422a27ea4a834fd0db10389f9478816f917", bytes: 8257421),
                .init(name: "tokens.txt", url: URL(string: "https://huggingface.co/csukuangfj/sherpa-onnx-streaming-zipformer-ar_en_id_ja_ru_th_vi_zh-2025-02-10/resolve/main/tokens.txt")!, sha256: "784f24950f6bcce1b0021035632dd60fd4617ecd8ca0581ab57d7b39d77ba5ab", bytes: 195244),
            ]
        ),
    ]
}

/// Remote model catalog manifest published at `LocalSpeechModelManager.manifestURL`.
public struct LocalSpeechModelManifest: Codable, Sendable {
    public let version: Int
    public let models: [LocalSpeechModelDescriptor]

    public init(version: Int, models: [LocalSpeechModelDescriptor]) {
        self.version = version
        self.models = models
    }
}

/// Resolved on-disk paths of an installed Zipformer transducer speech model.
public struct InstalledLocalSpeechModel: Sendable, Equatable {
    public let id: String
    public let encoder: URL
    public let decoder: URL
    public let joiner: URL
    public let tokens: URL

    public init(id: String, encoder: URL, decoder: URL, joiner: URL, tokens: URL) {
        self.id = id
        self.encoder = encoder
        self.decoder = decoder
        self.joiner = joiner
        self.tokens = tokens
    }
}
