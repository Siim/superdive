import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

@Suite("Local Speech Model Manager, Streaming Session & Dictation Inserter")
struct LocalSpeechAndDictationTests {
    private func makeTempDirectory(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("superdive-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func stageFakeInstalledModel(
        _ descriptor: LocalSpeechModelDescriptor,
        in root: URL,
        writeMarker: Bool = true
    ) throws -> URL {
        let modelDir = root.appendingPathComponent(descriptor.id, isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        for file in descriptor.files {
            try Data("fake-\(file.name)".utf8).write(to: modelDir.appendingPathComponent(file.name))
        }
        if writeMarker {
            let marker = try JSONEncoder().encode(descriptor)
            try marker.write(to: modelDir.appendingPathComponent("installed.json"))
        }
        return modelDir
    }

    // MARK: - LocalSpeechModelManager

    @Test func isolatedRootDetectsInstalledModelsAndRemovesCleanly() throws {
        let root = try makeTempDirectory("speech-primary")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = LocalSpeechModelManager(root: root)
        let kroko = try #require(LocalSpeechModelDescriptor.builtInCatalog.first { $0.id == "kroko-en-2025-08-06" })

        #expect(!manager.hasAnyInstalledModel())
        #expect(!manager.isInstalled(kroko.id))
        #expect(manager.installedModel(forLanguage: "en") == nil)

        // Files without installed.json marker do not count as installed.
        _ = try stageFakeInstalledModel(kroko, in: root, writeMarker: false)
        manager.refreshInstalled()
        #expect(!manager.isInstalled(kroko.id))

        // Writing installed.json completes installation and triggers observer notifications.
        let notifications = Mutex(0)
        let observerID = manager.addObserver {
            notifications.withLock { $0 += 1 }
        }
        defer { manager.removeObserver(observerID) }

        let modelDir = try stageFakeInstalledModel(kroko, in: root, writeMarker: true)
        manager.refreshInstalled()

        #expect(manager.hasAnyInstalledModel())
        #expect(manager.isInstalled(kroko.id))
        #expect(notifications.withLock { $0 } >= 1)

        let resolved = try #require(manager.installedModel(forLanguage: "en-US"))
        #expect(resolved.id == kroko.id)
        #expect(resolved.encoder.standardizedFileURL == modelDir.appendingPathComponent("encoder.onnx").standardizedFileURL)
        #expect(resolved.decoder.standardizedFileURL == modelDir.appendingPathComponent("decoder.onnx").standardizedFileURL)
        #expect(resolved.joiner.standardizedFileURL == modelDir.appendingPathComponent("joiner.onnx").standardizedFileURL)
        #expect(resolved.tokens.standardizedFileURL == modelDir.appendingPathComponent("tokens.txt").standardizedFileURL)

        // Removing deletes the directory from Superdive's own root and clears installed status.
        manager.remove(kroko)
        #expect(!manager.isInstalled(kroko.id))
        #expect(!manager.hasAnyInstalledModel())
        #expect(!FileManager.default.fileExists(atPath: modelDir.path))
    }

    @Test func fallbackRootReusesSuperscribeModelsReadOnly() throws {
        let superdiveRoot = try makeTempDirectory("speech-superdive")
        let superscribeFallback = try makeTempDirectory("speech-superscribe-fallback")
        defer {
            try? FileManager.default.removeItem(at: superdiveRoot)
            try? FileManager.default.removeItem(at: superscribeFallback)
        }

        let taltech = try #require(
            LocalSpeechModelDescriptor.builtInCatalog.first { $0.id == "taltech-et-en-large-int8-2026-08-10" }
        )
        let fallbackDir = try stageFakeInstalledModel(taltech, in: superscribeFallback, writeMarker: true)

        let manager = LocalSpeechModelManager(root: superdiveRoot, fallbackRoots: [superscribeFallback])

        #expect(manager.hasAnyInstalledModel())
        #expect(manager.isInstalled(taltech.id))

        // Both Estonian and English resolve to the shared TalTech model in the fallback directory.
        let estonian = try #require(manager.installedModel(forLanguage: "et"))
        #expect(estonian.id == taltech.id)
        #expect(estonian.encoder.standardizedFileURL == fallbackDir.appendingPathComponent("encoder.int8.onnx").standardizedFileURL)

        let englishFallback = try #require(manager.installedModel(forLanguage: "en"))
        #expect(englishFallback.id == taltech.id)

        // Removing only deletes from Superdive's own root and leaves the read-only fallback untouched.
        manager.remove(taltech)
        #expect(FileManager.default.fileExists(atPath: fallbackDir.path))
        #expect(manager.isInstalled(taltech.id))

        // If the same model is also installed in Superdive's primary root, primary takes precedence.
        let primaryDir = try stageFakeInstalledModel(taltech, in: superdiveRoot, writeMarker: true)
        manager.refreshInstalled()
        let preferredPrimary = try #require(manager.installedModel(forLanguage: "et"))
        #expect(preferredPrimary.encoder.standardizedFileURL == primaryDir.appendingPathComponent("encoder.int8.onnx").standardizedFileURL)
    }

    @Test @MainActor func uiStateReflectsManagerInstallState() throws {
        let root = try makeTempDirectory("speech-ui-state")
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = LocalSpeechModelManager(root: root)
        let uiState = LocalSpeechUIState(manager: manager)
        let kroko = try #require(uiState.catalog.first { $0.id == "kroko-en-2025-08-06" })

        #expect(uiState.catalog.count == 11)
        #expect(!uiState.hasAnyInstalled)
        #expect(!uiState.isDownloadingAny)
        #expect(!uiState.isInstalled(kroko.id))

        _ = try stageFakeInstalledModel(kroko, in: root, writeMarker: true)
        uiState.refresh()

        #expect(uiState.hasAnyInstalled)
        #expect(uiState.isInstalled(kroko.id))

        uiState.remove(kroko)
        #expect(!uiState.hasAnyInstalled)
        #expect(!uiState.isInstalled(kroko.id))
    }

    // MARK: - LocalStreamingSpeechSession & Ears.live

    @Test func int16PCMToFloatNormalizesSamplesIncludingUnalignedSlices() {
        let samples: [Int16] = [0, 16_384, -32_768, 32_767]
        let pcm = samples.withUnsafeBytes { Data($0) }

        let floats = LocalStreamingSpeechSession.int16PCMToFloat(pcm)
        #expect(floats.count == 4)
        #expect(abs(floats[0] - 0.0) < 1e-6)
        #expect(abs(floats[1] - 0.5) < 1e-6)
        #expect(abs(floats[2] - (-1.0)) < 1e-6)
        #expect(abs(floats[3] - (32_767.0 / 32_768.0)) < 1e-6)

        // Odd-offset slice verifies unaligned buffer fallback path produces identical samples.
        var padded = Data([0xFF])
        padded.append(pcm)
        let unalignedSlice = padded.dropFirst(1)
        #expect(LocalStreamingSpeechSession.int16PCMToFloat(unalignedSlice) == floats)

        // Empty and single-byte inputs return empty.
        #expect(LocalStreamingSpeechSession.int16PCMToFloat(Data()).isEmpty)
        #expect(LocalStreamingSpeechSession.int16PCMToFloat(Data([0x42])).isEmpty)
    }

    @Test func localSessionThrowsClearErrorWhenModelFilesAreMissing() async throws {
        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("superdive-missing-model-\(UUID().uuidString)", isDirectory: true)
        let model = InstalledLocalSpeechModel(
            id: "missing-model",
            encoder: missingDir.appendingPathComponent("encoder.onnx"),
            decoder: missingDir.appendingPathComponent("decoder.onnx"),
            joiner: missingDir.appendingPathComponent("joiner.onnx"),
            tokens: missingDir.appendingPathComponent("tokens.txt")
        )
        let session = LocalStreamingSpeechSession(model: model)

        do {
            try await session.connect()
            Issue.record("Expected SuperdiveError.scribe for missing local model files")
        } catch let error as SuperdiveError {
            guard case .scribe(let message) = error else {
                Issue.record("Expected .scribe error, got \(error)")
                return
            }
            #expect(message.contains("missing-model"))
        }

        // Transmit reports 0 billed cloud bytes.
        let transmitted = await session.transmit(pcm: Data(repeating: 0, count: 1280))
        #expect(transmitted == 0)
    }

    @Test func earsLiveThrowsActionableErrorWhenLocalSelectedWithoutInstalledModel() async throws {
        let emptyRoot = try makeTempDirectory("speech-empty-ears")
        defer { try? FileManager.default.removeItem(at: emptyRoot) }

        let emptyManager = LocalSpeechModelManager(root: emptyRoot)
        let ears = Ears.live(
            keys: KeyStore(secrets: EmptySecretStore(), environment: [:], devFiles: []),
            speechEngine: { .local },
            localModels: emptyManager
        )

        do {
            _ = try await ears.listen()
            Issue.record("Expected SuperdiveError.scribe when no on-device model is installed")
        } catch let error as SuperdiveError {
            guard case .scribe(let message) = error else {
                Issue.record("Expected .scribe error, got \(error)")
                return
            }
            #expect(message.contains("Settings"))
        }
    }

    // MARK: - DictationInserter

    @Test func textWithSmartLeadingSpaceHandlesAllBoundaryCharacters() {
        #expect(DictationInserter.textWithSmartLeadingSpace("", existingFieldValue: "Hello") == "")
        #expect(DictationInserter.textWithSmartLeadingSpace("   \n\t ", existingFieldValue: "Hello") == "")

        // Nil (unreadable Electron field) and empty fields insert trimmed text with no leading space.
        #expect(DictationInserter.textWithSmartLeadingSpace("  hello world  ", existingFieldValue: nil) == "hello world")
        #expect(DictationInserter.textWithSmartLeadingSpace("hello", existingFieldValue: "") == "hello")

        // Existing text ending in a word or punctuation gets a single leading space.
        #expect(DictationInserter.textWithSmartLeadingSpace("world", existingFieldValue: "Hello") == " world")
        #expect(DictationInserter.textWithSmartLeadingSpace("next sentence", existingFieldValue: "Done.") == " next sentence")

        // Existing text ending in whitespace or newline gets no extra space.
        #expect(DictationInserter.textWithSmartLeadingSpace("world", existingFieldValue: "Hello ") == "world")
        #expect(DictationInserter.textWithSmartLeadingSpace("world", existingFieldValue: "Hello\t") == "world")
        #expect(DictationInserter.textWithSmartLeadingSpace("world", existingFieldValue: "Hello\n") == "world")

        // Opening brackets and quotes get no leading space.
        for opener in ["(", "[", "{", "\"", "'", "\u{201C}"] {
            #expect(
                DictationInserter.textWithSmartLeadingSpace("hello", existingFieldValue: "prefix \(opener)") == "hello",
                "Expected no leading space after \(opener)"
            )
        }
    }

    @Test func dictationInserterRefusesEmptyAndSecureInputs() async {
        // Empty / whitespace-only returns .empty without touching accessibility.
        let normalAX = StubAccessibility(
            app: AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 42),
            focused: UIElement(id: 1, role: "AXTextArea", frame: .zero, isSecure: false),
            value: "Existing"
        )
        #expect(await DictationInserter.insert("   \n ", accessibility: normalAX) == .empty)

        // Secure event input active blocks immediately.
        let secureInputAX = StubAccessibility(
            app: AppInfo(name: "1Password"),
            focused: UIElement(id: 1, role: "AXTextField", frame: .zero, isSecure: false),
            value: nil,
            secureInput: true
        )
        #expect(await DictationInserter.insert("my password", accessibility: secureInputAX) == .blockedSecureInput)

        // Focused secure text field blocks immediately even if global secure input flag is false.
        let secureFieldAX = StubAccessibility(
            app: AppInfo(name: "Safari"),
            focused: UIElement(id: 2, role: "AXSecureTextField", frame: .zero, isSecure: true),
            value: nil,
            secureInput: false
        )
        #expect(await DictationInserter.insert("my password", accessibility: secureFieldAX) == .blockedSecureInput)
    }

    @Test func dictationInserterAppliesSmartSpacingAndReportsAppName() async {
        let pasted = Mutex<[String]>([])
        let notesAX = StubAccessibility(
            app: AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 100),
            focused: UIElement(id: 1, role: "AXTextArea", frame: .zero, isSecure: false),
            value: "Hello"
        )

        let outcome = await DictationInserter.insert("  world  ", accessibility: notesAX) { text in
            pasted.withLock { $0.append(text) }
        }

        #expect(outcome == .inserted(characterCount: 6, appName: "Notes"))
        #expect(pasted.withLock { $0 } == [" world"])

        // Unreadable Electron focusedValue == nil inserts trimmed text without extra leading space on first segment,
        // and prepends a single space on continuation segments within the same dictation run (except before punctuation).
        let electronAX = StubAccessibility(
            app: AppInfo(name: "Slack"),
            focused: UIElement(id: 2, role: "AXTextArea", frame: .zero, isSecure: false),
            value: nil
        )
        let secondOutcome = await DictationInserter.insert("  ship it  ", accessibility: electronAX) { text in
            pasted.withLock { $0.append(text) }
        }
        #expect(secondOutcome == .inserted(characterCount: 7, appName: "Slack"))

        let continuationOutcome = await DictationInserter.insert(
            "right away.",
            accessibility: electronAX,
            prependSpaceWhenUnknown: true
        ) { text in
            pasted.withLock { $0.append(text) }
        }
        #expect(continuationOutcome == .inserted(characterCount: 12, appName: "Slack"))

        let punctuationOutcome = await DictationInserter.insert(
            "!",
            accessibility: electronAX,
            prependSpaceWhenUnknown: true
        ) { text in
            pasted.withLock { $0.append(text) }
        }
        #expect(punctuationOutcome == .inserted(characterCount: 1, appName: "Slack"))
        #expect(pasted.withLock { $0 } == [" world", "ship it", " right away.", "!"])
    }

    @Test func realInstalledSherpaOnnxModelConnectsDecodesAndCommitsWithoutHanging() async throws {
        // Runs against any real installed model (e.g., Superscribe Lite's cached Kroko or TalTech model)
        // when present on disk; skips cleanly on bare CI runners with no downloaded models.
        let manager = LocalSpeechModelManager.shared
        guard let installed = manager.installedModel(forLanguage: "en")
            ?? manager.installedModel(forLanguage: "et") else {
            return
        }

        let session = LocalStreamingSpeechSession(model: installed)
        let collector = Task<[TranscriptEvent], Never> {
            var collected: [TranscriptEvent] = []
            for await event in session.events {
                collected.append(event)
            }
            return collected
        }

        try await session.connect()
        // 0.5 s of 16 kHz mono Int16 silence (16,000 bytes).
        let silence = Data(repeating: 0, count: 16_000)
        let transmitted = await session.transmit(pcm: silence)
        #expect(transmitted == 0, "on-device ASR never bills cloud bytes")
        await session.commit()
        await session.close()

        let events = await collector.value
        #expect(events.contains(.started))
        #expect(events.contains { if case .committed = $0 { return true }; return false })
    }
}

// MARK: - Test Doubles

private struct EmptySecretStore: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ value: String, account: String) throws {}
    func delete(account: String) throws {}
}

private struct StubAccessibility: Accessibility {
    var app: AppInfo?
    var focused: UIElement?
    var value: String?
    var secureInput = false

    func frontmostApp() async -> AppInfo? { app }
    func actionableElement(at point: CGPoint) async -> UIElement? { nil }
    func lookalikes(of element: UIElement) async -> [UIElement] { [] }
    func focusedElement() async -> UIElement? { focused }
    func focusedValue() async -> String? { value }
    func summary(limit: Int) async -> [UIElement] { [] }
    func isSecureInputActive() -> Bool { secureInput }
}
