import AppKit
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

/// A speech model on this Mac, for the one check that decodes with a real one.
private let realInstalledModel = LocalSpeechModelManager.shared.installedModel(forLanguage: "en")
    ?? LocalSpeechModelManager.shared.installedModel(forLanguage: "et")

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

    /// The on-device engine ends a request no sooner than Scribe would, also one said without a pause.
    @Test func theOnDeviceEngineWaitsAsLongAsScribeDoes() {
        var config = ScribeConfig(vadSilenceThresholdSecs: ScribeConfig.openMicSilence)
        #expect(LocalSpeechEndpoint(config) == LocalSpeechEndpoint())
        #expect(LocalSpeechEndpoint().silence == 1.2 && LocalSpeechEndpoint().longest == 30)
        config.vadSilenceThresholdSecs = ScribeConfig.pushToTalkSilence
        #expect(LocalSpeechEndpoint(config).silence == 1.5)
        #expect(LocalSpeechEndpoint(config).longest >= 300)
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

    /// The download server hears from this Mac only when the user chose, opened or downloaded something: looking at what is
    /// installed, as Settings, Setup and the microphone do, stays local.
    @Test @MainActor func theModelListIsAskedForOnlyOnRequest() async throws {
        let root = try makeTempDirectory("speech-list")
        defer { try? FileManager.default.removeItem(at: root) }
        let asked = Mutex(0)
        let old = try #require(LocalSpeechModelDescriptor.builtInCatalog.first)
        let list = try JSONEncoder().encode(LocalSpeechModelManifest(version: 1, models: [
            LocalSpeechModelDescriptor(id: old.id, name: "From the server", languages: old.languages, engine: old.engine,
                                       license: old.license, attribution: old.attribution, files: old.files),
        ]))
        let manager = LocalSpeechModelManager(root: root, loadList: {
            asked.withLock { $0 += 1 }
            return list
        })
        let state = LocalSpeechUIState(manager: manager)
        state.refresh()
        _ = manager.installedModel(forLanguage: "en")
        _ = manager.preferredDescriptor(forLanguage: "et")
        #expect(asked.withLock { $0 } == 0)
        #expect(state.catalog.count == LocalSpeechModelDescriptor.builtInCatalog.count, "the built-in list is there without asking")
        await state.refreshManifest()
        #expect(asked.withLock { $0 } == 1)
        #expect(state.catalog.map(\.name) == ["From the server"])
    }

    /// A download takes the files the server lists now, asked once. The file is here already, so nothing is fetched.
    @Test func aDownloadUsesTheCurrentList() async throws {
        let root = try makeTempDirectory("speech-download")
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try #require(LocalSpeechModelDescriptor.builtInCatalog.first)
        let folder = root.appendingPathComponent(old.id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = try old.files.map { file in
            let content = Data("new \(file.name)".utf8), place = folder.appendingPathComponent(file.name)
            try content.write(to: place)
            return LocalSpeechModelDescriptor.File(name: file.name, url: file.url,
                                                   sha256: try LocalSpeechModelManager.sha256(of: place), bytes: Int64(content.count))
        }
        let asked = Mutex(0)
        let list = try JSONEncoder().encode(LocalSpeechModelManifest(version: 1, models: [
            LocalSpeechModelDescriptor(id: old.id, name: old.name, languages: old.languages, engine: old.engine,
                                       license: old.license, attribution: old.attribution, files: files),
        ]))
        let manager = LocalSpeechModelManager(root: root, loadList: {
            asked.withLock { $0 += 1 }
            return list
        })
        manager.download(old)
        for _ in 0..<500 where manager.isDownloading(old.id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(manager.lastErrorSnapshot() == nil)
        #expect(manager.isInstalled(old.id))
        #expect(asked.withLock { $0 } == 1)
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

    @Test func dictatedTextIsSpacedByWhatStandsBeforeTheCaret() {
        #expect(DictationInserter.spaced("world", after: .after("o"), continues: false) == " world")
        #expect(DictationInserter.spaced("next", after: .after("."), continues: false) == " next")
        for before: Character in [" ", "\t", "\n", "(", "[", "{", "\"", "'", "\u{201C}"] {
            #expect(DictationInserter.spaced("world", after: .after(before), continues: true) == "world")
        }
        #expect(DictationInserter.spaced("hello", after: .start, continues: false) == "hello")
        #expect(DictationInserter.spaced("hello", after: .unknown, continues: false) == "hello")
        // Web editors that always report the caret at the start, and unreadable ones, still get sentences apart.
        #expect(DictationInserter.spaced("hello", after: .start, continues: true) == " hello")
        #expect(DictationInserter.spaced("hello", after: .unknown, continues: true) == " hello")
        #expect(DictationInserter.spaced("!", after: .after("o"), continues: true) == "!")
    }

    @Test func theCaretIsReadFromItsPlaceInTheTextNotTheEnd() {
        #expect(DictationTarget.caret(in: "Hello world", at: 6) == .after(" "))
        #expect(DictationTarget.caret(in: "Hello world", at: 5) == .after("o"))
        // A placeholder reported as the value: the caret is still at the start.
        #expect(DictationTarget.caret(in: "Ask anything", at: 0) == .start)
        #expect(DictationTarget.caret(in: "Tere 👋🏽", at: ("Tere 👋🏽" as NSString).length) == .after("👋🏽"))
        #expect(DictationTarget.caret(in: "Hi", at: 9) == .unknown)
    }

    // MARK: Paste, on a clipboard of the test's own

    @MainActor private func clipboard(holding text: String) -> NSPasteboard {
        // Not `withUniqueName`: macOS gives two processes the same name now and then (9 of 24,000), and two test runs at once
        // took the words off each other's clipboard.
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("superdive-tests-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return pasteboard
    }

    /// An app that takes 400 ms to handle ⌘V got the user's old clipboard while the paste waited a fixed 140 ms.
    @Test @MainActor func aSlowAppStillGetsTheDictationAndTheClipboardComesBack() async {
        let pasteboard = clipboard(holding: "copied earlier")
        defer { pasteboard.releaseGlobally() }
        var app: Task<String?, Never>?
        let taken = await DictationInserter.paste("dictated", on: pasteboard, limit: .seconds(10)) {
            app = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                return pasteboard.string(forType: .string)
            }
        }
        #expect(taken)
        #expect(await app?.value == "dictated")
        #expect(pasteboard.string(forType: .string) == "copied earlier")
    }

    /// Dictation as the real one, with this clipboard and no app that reads it. `press`: what happens instead.
    @MainActor private func dictates(on pasteboard: NSPasteboard, press: @escaping @MainActor @Sendable () -> Void = {}) -> DictatingField {
        let notes = StubAccessibility(app: AppInfo(name: "Notes"), target: DictationTarget(isSecure: false, caret: .after("o")))
        let name = pasteboard.name
        return DictatingField(accessibility: notes, keys: .init(
            paste: { @MainActor text in
                await DictationInserter.paste(text, on: NSPasteboard(name: name), limit: .milliseconds(50)) { press() }
            }, delete: {}, copy: { @MainActor text in DictationInserter.copy(text, to: NSPasteboard(name: name)) }))
    }

    @Test @MainActor func dictationNoAppTakesStaysOnTheClipboard() async {
        let pasteboard = clipboard(holding: "copied earlier")
        defer { pasteboard.releaseGlobally() }
        #expect(await dictates(on: pasteboard).type("dictated", continues: false) == .notTaken(text: "dictated"))
        #expect(pasteboard.string(forType: .string) == "dictated")
        // The HUD says it is there to paste, so it is, also when something was copied in that second.
        let name = pasteboard.name
        let copying = dictates(on: pasteboard) {
            NSPasteboard(name: name).clearContents()
            NSPasteboard(name: name).setString("copied just now", forType: .string)
        }
        #expect(await copying.type("again", continues: false) == .notTaken(text: "again"))
        #expect(pasteboard.string(forType: .string) == "again")
    }

    /// A second sentence no app takes doesn't push the first off the clipboard, whichever way each came there.
    @Test @MainActor func wordsKeptForPastingAddUpWhileTheyAreThere() async {
        let pasteboard = clipboard(holding: "copied earlier")
        defer { pasteboard.releaseGlobally() }
        func read() -> String? { pasteboard.string(forType: .string) }
        DictationInserter.copy("Hello Anna.", to: pasteboard)
        #expect(read() == "Hello Anna.")
        DictationInserter.copy("See you.", to: pasteboard)
        #expect(read() == "Hello Anna. See you.")
        _ = await dictates(on: pasteboard).type("On Friday", continues: false)
        #expect(read() == "Hello Anna. See you. On Friday")
        // One that is typed in between goes through the clipboard, and leaves them there.
        let taken = await DictationInserter.paste("typed", on: pasteboard, limit: .seconds(10)) {
            _ = pasteboard.string(forType: .string)
        }
        #expect(taken && read() == "Hello Anna. See you. On Friday")
        DictationInserter.copy("then.", to: pasteboard)
        #expect(read() == "Hello Anna. See you. On Friday then.")
        // Something the user copies meanwhile ends it.
        pasteboard.clearContents()
        pasteboard.setString("copied just now", forType: .string)
        DictationInserter.copy("Bye.", to: pasteboard)
        #expect(read() == "Bye.")
        // Another clipboard has its own.
        let other = clipboard(holding: "x")
        defer { other.releaseGlobally() }
        DictationInserter.copy("Else.", to: other)
        #expect(other.string(forType: .string) == "Else.")
    }

    /// An edit no app took: nothing of it is left behind.
    @Test @MainActor func aReplacementNoAppTakesGivesTheClipboardBack() async {
        let pasteboard = clipboard(holding: "copied earlier")
        defer { pasteboard.releaseGlobally() }
        #expect(!(await DictationInserter.paste("shorter", on: pasteboard, limit: .milliseconds(100)) {}))
        #expect(pasteboard.string(forType: .string) == "copied earlier")
    }

    @Test @MainActor func somethingCopiedDuringThePasteIsKept() async {
        let pasteboard = clipboard(holding: "copied earlier")
        defer { pasteboard.releaseGlobally() }
        _ = await DictationInserter.paste("dictated", on: pasteboard, limit: .seconds(1)) {
            pasteboard.clearContents()
            pasteboard.setString("copied just now", forType: .string)
        }
        #expect(pasteboard.string(forType: .string) == "copied just now")
    }

    @Test func dictationNeverGoesIntoAPasswordField() async {
        let pasted = Mutex<[String]>([])
        let paste: @Sendable (String) async -> Bool = { text in pasted.withLock { $0.append(text) }; return true }
        let notes = StubAccessibility(app: AppInfo(name: "Notes"), target: DictationTarget(isSecure: false, caret: .start))
        #expect(await DictationInserter.insert("   \n ", accessibility: notes, paste: paste) == .empty)

        // Secure event input (what password fields turn on), also when Accessibility says nothing about the focus.
        let secureInput = StubAccessibility(app: AppInfo(name: "1Password"), target: nil, secureInput: true)
        #expect(await DictationInserter.insert("my password", accessibility: secureInput, paste: paste) == .blockedSecureInput)
        // A password field in an app that doesn't turn it on.
        let secureField = StubAccessibility(app: AppInfo(name: "Safari"), target: DictationTarget(isSecure: true, caret: .unknown))
        #expect(await DictationInserter.insert("my password", accessibility: secureField, paste: paste) == .blockedSecureInput)
        #expect(pasted.withLock { $0 }.isEmpty)
    }

    @Test func dictationReportsWhereItWentOrThatNothingTookIt() async {
        let pasted = Mutex<[String]>([])
        let paste: @Sendable (String) async -> Bool = { text in pasted.withLock { $0.append(text) }; return true }
        let notes = StubAccessibility(app: AppInfo(name: "Notes"), target: DictationTarget(isSecure: false, caret: .after("o")))
        #expect(await DictationInserter.insert("  world  ", accessibility: notes, paste: paste)
                == .inserted(DictatedPiece(text: " world", place: nil), appName: "Notes"))
        // An editor Accessibility can't read: only a sentence that follows another gets a space.
        let slack = StubAccessibility(app: AppInfo(name: "Slack"), target: nil)
        #expect(await DictationInserter.insert("ship it", accessibility: slack, paste: paste)
                == .inserted(DictatedPiece(text: "ship it", place: nil), appName: "Slack"))
        #expect(await DictationInserter.insert("right away.", accessibility: slack, continues: true, paste: paste)
                == .inserted(DictatedPiece(text: " right away.", place: nil), appName: "Slack"))
        #expect(pasted.withLock { $0 } == [" world", "ship it", " right away."])

        #expect(await DictationInserter.insert(" lost? ", accessibility: slack, continues: true) { _ in false }
                == .notTaken(text: "lost?"))
    }

    /// Runs against any real installed model (e.g., Superscribe Lite's cached Kroko or TalTech model); skipped where none
    /// is on disk, as on bare CI runners.
    @Test(.enabled(if: realInstalledModel != nil, "no speech model is installed"))
    func realInstalledSherpaOnnxModelConnectsDecodesAndCommitsWithoutHanging() async throws {
        let installed = try #require(realInstalledModel)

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

    /// As the process ends: the call in progress is let through to its end, and nothing calls the library after it. It threw
    /// a C++ exception then, and quitting during on-device speech looked like a crash.
    @Test(.enabled(if: realInstalledModel != nil, "no speech model is installed"))
    func onceClosedNothingReachesTheSpeechLibrary() async throws {
        let installed = try #require(realInstalledModel)
        let cache = LocalStreamingRecognizerCache()
        let lease = try await cache.checkout(model: installed, endpoint: LocalSpeechEndpoint())
        let started = Mutex(false), ended = Mutex(false)
        async let inProgress = cache.use(lease) { _ in
            started.withLock { $0 = true }
            usleep(100_000)
            ended.withLock { $0 = true }
            return 1
        }
        #expect(await Starved.eventually { started.withLock { $0 } })
        cache.close(within: 60)
        #expect(ended.withLock { $0 }, "it waits for the call in progress")
        #expect(await inProgress == 1)
        #expect(await cache.use(lease) { _ in 2 } == nil)
        cache.release(lease)
        await #expect(throws: CancellationError.self) { _ = try await cache.checkout(model: installed, endpoint: LocalSpeechEndpoint()) }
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
    var target: DictationTarget?
    var secureInput = false

    func frontmostApp() async -> AppInfo? { app }
    func actionableElement(at point: CGPoint) async -> UIElement? { nil }
    func lookalikes(of element: UIElement) async -> [UIElement] { [] }
    func focusedElement() async -> UIElement? { nil }
    func focusedValue() async -> String? { nil }
    func dictationTarget() async -> DictationTarget? { target }
    func summary(limit: Int) async -> [UIElement] { [] }
    func isSecureInputActive() -> Bool { secureInput }
}
