import Foundation
import SuperdiveCore
import Testing

@Suite("Local Speech Engine Settings & Catalog")
struct LocalSpeechSettingsTests {
    @Test func speechEngineLabelsAndCodableRoundTrip() throws {
        #expect(SpeechEngine.allCases == [.elevenLabs, .local])
        #expect(SpeechEngine.elevenLabs.label == "ElevenLabs Scribe (Cloud)")
        #expect(SpeechEngine.local.label == "On-Device (Offline, Free)")
        #expect(SpeechEngine.elevenLabs.shortLabel == "ElevenLabs Cloud")
        #expect(SpeechEngine.local.shortLabel == "On-Device (Offline)")
        #expect(!SpeechEngine.elevenLabs.summary.isEmpty)
        #expect(!SpeechEngine.local.summary.isEmpty)

        for engine in SpeechEngine.allCases {
            let encoded = try JSONEncoder().encode(engine)
            let decoded = try JSONDecoder().decode(SpeechEngine.self, from: encoded)
            #expect(decoded == engine)
        }
    }

    @Test func builtInCatalogHasAllElevenVerifiedModelsAndValidChecksums() throws {
        let catalog = LocalSpeechModelDescriptor.builtInCatalog
        #expect(catalog.count == 11)
        #expect(Set(catalog.map(\.id)).count == 11)

        // Kroko English and TalTech Estonian & English lead the catalog for quick discovery.
        #expect(catalog[0].id == "kroko-en-2025-08-06")
        #expect(catalog[1].id == "taltech-et-en-large-int8-2026-08-10")

        let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
        for model in catalog {
            #expect(!model.id.isEmpty)
            #expect(!model.name.isEmpty)
            #expect(!model.languages.isEmpty)
            #expect(model.engine == "sherpa-online-transducer")
            #expect(!model.license.isEmpty)
            #expect(!model.attribution.isEmpty)
            #expect(model.totalBytes > 0)
            #expect(!model.sizeLabel.isEmpty)
            #expect(!model.downloadHost.isEmpty)

            // Every transducer model provides encoder, decoder, joiner, and tokens.txt.
            #expect(model.files.contains { $0.name.hasPrefix("encoder") }, "Missing encoder in \(model.id)")
            #expect(model.files.contains { $0.name.hasPrefix("decoder") }, "Missing decoder in \(model.id)")
            #expect(model.files.contains { $0.name.hasPrefix("joiner") }, "Missing joiner in \(model.id)")
            #expect(model.file(named: "tokens.txt") != nil, "Missing tokens.txt in \(model.id)")

            for file in model.files {
                #expect(file.bytes > 0, "Expected positive size for \(model.id)/\(file.name)")
                #expect(file.url.scheme == "https", "Expected HTTPS URL for \(model.id)/\(file.name)")
                #expect(file.sha256.count == 64, "Expected 64-char SHA-256 for \(model.id)/\(file.name)")
                #expect(
                    file.sha256.unicodeScalars.allSatisfy { hexChars.contains($0) },
                    "Expected lowercase hex SHA-256 for \(model.id)/\(file.name)"
                )
            }
        }

        // Manifest & descriptor round-trip cleanly through JSON.
        let manifest = LocalSpeechModelManifest(version: 1, models: catalog)
        let data = try JSONEncoder().encode(manifest)
        let decoded = try JSONDecoder().decode(LocalSpeechModelManifest.self, from: data)
        #expect(decoded.version == 1)
        #expect(decoded.models == catalog)
    }

    @Test func languageMapNormalizesISO639AndBCP47Codes() {
        #expect(LocalSpeechLanguageMap.iso639_3(for: "en") == "eng")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "en-US") == "eng")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "EN_gb") == "eng")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "eng") == "eng")

        #expect(LocalSpeechLanguageMap.iso639_3(for: "et") == "est")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "et-EE") == "est")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "est") == "est")

        #expect(LocalSpeechLanguageMap.iso639_3(for: "fr") == "fra")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "de") == "deu")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "es") == "spa")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "it") == "ita")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "nl") == "nld")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "pt-BR") == "por")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "sv") == "swe")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "ru") == "rus")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "ar") == "ara")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "id") == "ind")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "ja") == "jpn")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "th") == "tha")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "vi") == "vie")
        #expect(LocalSpeechLanguageMap.iso639_3(for: "zh-CN") == "zho")

        #expect(LocalSpeechLanguageMap.iso639_3(for: "auto") == nil)
        #expect(LocalSpeechLanguageMap.iso639_3(for: "AUTO") == nil)
        #expect(LocalSpeechLanguageMap.iso639_3(for: "") == nil)
        #expect(LocalSpeechLanguageMap.iso639_3(for: "   ") == nil)
        #expect(LocalSpeechLanguageMap.iso639_3(for: nil) == nil)

        #expect(LocalSpeechLanguageMap.displayName(for: "est") == "Estonian")
        #expect(LocalSpeechLanguageMap.displayName(for: "eng") == "English")
        #expect(LocalSpeechLanguageMap.displayName(for: "deu") == "German")
        #expect(LocalSpeechLanguageMap.displayName(for: "jpn") == "Japanese")
        #expect(LocalSpeechLanguageMap.displayName(for: "et") == "Estonian")
    }

    @Test func supportsLanguageMatchesBilingualTalTechAndStandardModels() throws {
        let catalog = LocalSpeechModelDescriptor.builtInCatalog
        let taltech = try #require(catalog.first { $0.id == "taltech-et-en-large-int8-2026-08-10" })
        let krokoEN = try #require(catalog.first { $0.id == "kroko-en-2025-08-06" })
        let starling = try #require(catalog.first { $0.id == "pcstarling-multilingual-int8-2025-02-10" })

        #expect(taltech.supports(languageCode: "et"))
        #expect(taltech.supports(languageCode: "et-EE"))
        #expect(taltech.supports(languageCode: "est"))
        #expect(taltech.supports(languageCode: "en"))
        #expect(taltech.supports(languageCode: "en-US"))
        #expect(taltech.supports(languageCode: "eng"))
        #expect(!taltech.supports(languageCode: "de"))
        #expect(!taltech.supports(languageCode: nil))

        #expect(krokoEN.supports(languageCode: "en"))
        #expect(krokoEN.supports(languageCode: "eng"))
        #expect(!krokoEN.supports(languageCode: "et"))

        for code in ["ru", "ar", "id", "ja", "th", "vi", "zh"] {
            #expect(starling.supports(languageCode: code), "Expected multilingual model to support \(code)")
        }
    }

    @Test func preferredModelSelectsByOverrideLanguageAndInstalledFallback() {
        let catalog = LocalSpeechModelDescriptor.builtInCatalog

        // Estonian primary or secondary selects TalTech ET-EN.
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: "et",
                secondary: nil,
                preferredModelID: nil,
                in: catalog
            )?.id == "taltech-et-en-large-int8-2026-08-10"
        )
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: "en-US",
                secondary: "et-EE",
                preferredModelID: nil,
                in: catalog
            )?.id == "taltech-et-en-large-int8-2026-08-10"
        )

        // English and auto select Kroko English.
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: "en",
                secondary: nil,
                preferredModelID: nil,
                in: catalog
            )?.id == "kroko-en-2025-08-06"
        )
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: "auto",
                secondary: nil,
                preferredModelID: nil,
                in: catalog
            )?.id == "kroko-en-2025-08-06"
        )
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: nil,
                secondary: nil,
                preferredModelID: nil,
                in: catalog
            )?.id == "kroko-en-2025-08-06"
        )

        // Other languages match their respective models.
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: "de",
                secondary: nil,
                preferredModelID: nil,
                in: catalog
            )?.id == "kroko-de-2025-08-06"
        )
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: "fr",
                secondary: nil,
                preferredModelID: nil,
                in: catalog
            )?.id == "kroko-fr-2025-08-06"
        )
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: "ru",
                secondary: nil,
                preferredModelID: nil,
                in: catalog
            )?.id == "vosk-ru-small-int8-2025-08-16"
        )

        // Explicit preferredModelID overrides language defaults when present (and installed if filtered).
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: "en",
                secondary: nil,
                preferredModelID: "kroko-de-2025-08-06",
                in: catalog
            )?.id == "kroko-de-2025-08-06"
        )
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: "en",
                secondary: nil,
                preferredModelID: "kroko-de-2025-08-06",
                in: catalog,
                installedIDs: ["kroko-en-2025-08-06"]
            )?.id == "kroko-en-2025-08-06"
        )

        // Installed fallback: when Kroko EN is absent but TalTech ET-EN is installed, English/auto uses TalTech.
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: "en",
                secondary: nil,
                preferredModelID: nil,
                in: catalog,
                installedIDs: ["taltech-et-en-large-int8-2026-08-10"]
            )?.id == "taltech-et-en-large-int8-2026-08-10"
        )
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: nil,
                secondary: nil,
                preferredModelID: nil,
                in: catalog,
                installedIDs: ["kroko-sv-2025-08-06"]
            )?.id == "kroko-sv-2025-08-06"
        )

        // Empty installed set returns nil.
        #expect(
            LocalSpeechModelDescriptor.preferredModel(
                forLanguage: "en",
                secondary: nil,
                preferredModelID: nil,
                in: catalog,
                installedIDs: []
            ) == nil
        )
    }
}
