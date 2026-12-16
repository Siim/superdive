import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

@Suite("MLXModelManager & MLXVisionEngine")
struct MLXModelManagerTests {
    private func makeTempModelsRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("superdive-mlx-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func writeFile(at url: URL, data: Data) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url)
    }

    // MARK: - Download Readiness Validation

    @Test("isModelDownloaded requires config.json and a non-empty safetensors file")
    func isModelDownloadedValidation() throws {
        let root = try makeTempModelsRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = MLXModelManager(modelsRootURL: root)
        let modelID = "mlx-community/gemma-4-e2b-it-4bit"
        let dir = manager.modelDirectory(for: modelID)

        // 1. Directory does not exist yet.
        #expect(!manager.isModelDownloaded(modelID))

        // 2. Empty directory exists.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #expect(!manager.isModelDownloaded(modelID))

        // 3. Only config.json exists (no .safetensors).
        try writeFile(
            at: dir.appendingPathComponent("config.json"),
            data: Data(#"{"model_type":"gemma4"}"#.utf8)
        )
        #expect(!manager.isModelDownloaded(modelID))

        // 4. config.json + 0-byte .safetensors file.
        let weightsURL = dir.appendingPathComponent("model.safetensors")
        try writeFile(at: weightsURL, data: Data())
        #expect(!manager.isModelDownloaded(modelID))

        // 5. config.json + non-empty .safetensors file -> ready.
        try writeFile(at: weightsURL, data: Data([0x01, 0x02, 0x03, 0x04]))
        #expect(manager.isModelDownloaded(modelID))

        // 6. Active/aborted download marker invalidates readiness even when files exist.
        let markerURL = dir.appendingPathComponent(MLXModelManager.incompleteMarkerFilename)
        try writeFile(at: markerURL, data: Data("downloading".utf8))
        #expect(!manager.isModelDownloaded(modelID))

        // Removing marker restores readiness.
        try FileManager.default.removeItem(at: markerURL)
        #expect(manager.isModelDownloaded(modelID))

        // 7. Missing config.json (even with non-empty weights) -> not ready.
        try FileManager.default.removeItem(at: dir.appendingPathComponent("config.json"))
        #expect(!manager.isModelDownloaded(modelID))
    }

    @Test("downloadedModelIDs returns only valid downloaded candidates")
    func downloadedModelIDsFiltersCandidates() throws {
        let root = try makeTempModelsRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = MLXModelManager(modelsRootURL: root)
        let readyID = LocalVisionModelPreset.gemma4E2B.id
        let partialID = LocalVisionModelPreset.qwen3VL4B.id
        let missingID = LocalVisionModelPreset.uiTars7B.id

        let readyDir = manager.modelDirectory(for: readyID)
        try writeFile(at: readyDir.appendingPathComponent("config.json"), data: Data("{}".utf8))
        try writeFile(at: readyDir.appendingPathComponent("model-00001.safetensors"), data: Data(repeating: 0xAB, count: 128))

        let partialDir = manager.modelDirectory(for: partialID)
        try writeFile(at: partialDir.appendingPathComponent("config.json"), data: Data("{}".utf8))

        let found = manager.downloadedModelIDs(checking: [readyID, partialID, missingID])
        #expect(found == [readyID])
    }

    // MARK: - Disk Usage & Deletion

    @Test("diskUsageBytes accurately sums regular files across nested subdirectories")
    func diskUsageBytesSumsNestedFiles() throws {
        let root = try makeTempModelsRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = MLXModelManager(modelsRootURL: root)
        let modelID = LocalVisionModelPreset.qwen3VL4B.id
        #expect(manager.diskUsageBytes(for: modelID) == 0)

        let dir = manager.modelDirectory(for: modelID)
        try writeFile(at: dir.appendingPathComponent("config.json"), data: Data(repeating: 0x31, count: 250))
        try writeFile(at: dir.appendingPathComponent("model.safetensors"), data: Data(repeating: 0x32, count: 4_096))
        try writeFile(
            at: dir.appendingPathComponent("nested/sub/tokenizer.json"),
            data: Data(repeating: 0x33, count: 1_024)
        )

        #expect(manager.diskUsageBytes(for: modelID) == Int64(250 + 4_096 + 1_024))
    }

    @Test("deleteModel removes model directory and marks model as not downloaded")
    func deleteModelRemovesFilesAndUpdatesReadiness() async throws {
        let root = try makeTempModelsRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = MLXModelManager(modelsRootURL: root)
        let modelID = LocalVisionModelPreset.gemma4E2B.id
        let dir = manager.modelDirectory(for: modelID)

        try writeFile(at: dir.appendingPathComponent("config.json"), data: Data("{}".utf8))
        try writeFile(at: dir.appendingPathComponent("weights.safetensors"), data: Data(repeating: 0x7F, count: 512))

        #expect(manager.isModelDownloaded(modelID))
        #expect(manager.diskUsageBytes(for: modelID) > 0)

        try await manager.deleteModel(modelID)

        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(!manager.isModelDownloaded(modelID))
        #expect(manager.diskUsageBytes(for: modelID) == 0)

        // Deleting again when already absent is a clean no-op.
        try await manager.deleteModel(modelID)
    }

    @Test("download returns immediately without network when valid model already exists on disk")
    func downloadShortCircuitsWhenAlreadyDownloaded() async throws {
        let root = try makeTempModelsRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = MLXModelManager(modelsRootURL: root)
        let modelID = LocalVisionModelPreset.gemma4E2B.id
        let dir = manager.modelDirectory(for: modelID)
        try writeFile(at: dir.appendingPathComponent("config.json"), data: Data("{}".utf8))
        try writeFile(at: dir.appendingPathComponent("model.safetensors"), data: Data(repeating: 0x11, count: 64))

        let updates = Mutex<[LocalVisionModelProgress]>([])
        let returnedURL = try await manager.download(modelID: modelID) { progress in
            updates.withLock { $0.append(progress) }
        }

        #expect(returnedURL.standardizedFileURL == dir.standardizedFileURL)
        let captured = updates.withLock { $0 }
        #expect(captured.count == 1)
        #expect(captured.first?.phase == .ready)
        #expect(captured.first?.fractionCompleted == 1.0)
    }

    // MARK: - Refusal Without Silent Download

    @Test("loadContainer refuses cleanly when model is not downloaded")
    func loadContainerRefusesWhenNotDownloaded() async throws {
        let root = try makeTempModelsRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = MLXModelManager(modelsRootURL: root)
        let modelID = LocalVisionModelPreset.qwen3VL4B.id

        do {
            _ = try await manager.loadContainer(for: modelID)
            Issue.record("Expected SuperdiveError.refused when model is not downloaded")
        } catch let error as SuperdiveError {
            guard case .refused(let message) = error else {
                Issue.record("Expected .refused, got \(error)")
                return
            }
            #expect(message.contains(modelID))
        }

        #expect(await manager.loadedModelIDs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: manager.modelDirectory(for: modelID).path))
    }

    @Test("MLXVisionEngine.complete refuses cleanly when model is not downloaded")
    func visionEngineCompleteRefusesWhenNotDownloaded() async throws {
        let root = try makeTempModelsRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = MLXModelManager(modelsRootURL: root)
        let engine = MLXVisionEngine(manager: manager)
        let modelID = LocalVisionModelPreset.gemma4E2B.id

        #expect(!(await engine.isModelReady(modelID)))

        let frame = Frame(
            sequence: 1,
            capturedAt: ContinuousClock().now,
            image: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            format: .jpeg,
            pixelSize: CGSize(width: 100, height: 100),
            displayFrame: CGRect(x: 0, y: 0, width: 100, height: 100)
        )

        do {
            _ = try await engine.complete(
                modelID: modelID,
                systemPrompt: "You are a fast reflex classifier.",
                userPrompt: "Is the page ready?",
                image: frame,
                maxTokens: 32,
                temperature: 0.0
            )
            Issue.record("Expected SuperdiveError.refused when model is not downloaded")
        } catch let error as SuperdiveError {
            guard case .refused(let message) = error else {
                Issue.record("Expected .refused, got \(error)")
                return
            }
            #expect(message.contains(modelID))
        }

        #expect(!FileManager.default.fileExists(atPath: manager.modelDirectory(for: modelID).path))
    }

    // MARK: - Path Traversal Safety

    @Test("Path traversal model IDs stay strictly inside modelsRootURL")
    func pathTraversalStaysInsideModelsRoot() async throws {
        let root = try makeTempModelsRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = MLXModelManager(modelsRootURL: root)
        let normalizedRoot = manager.modelsRootURL.standardizedFileURL
        let rootPrefix = normalizedRoot.path.hasSuffix("/") ? normalizedRoot.path : normalizedRoot.path + "/"

        let hostileIDs = [
            "../../etc/passwd",
            "../secret",
            "/etc/passwd",
            "org/../../evil",
            "..",
            ".",
            "",
            "   ",
            "foo\\..\\bar",
        ]

        for hostile in hostileIDs {
            let resolved = manager.modelDirectory(for: hostile).standardizedFileURL
            #expect(resolved.path.hasPrefix(rootPrefix), "Expected \(resolved.path) inside \(rootPrefix)")
            #expect(resolved.deletingLastPathComponent().standardizedFileURL == normalizedRoot)
            #expect(!resolved.pathComponents.contains(".."))
            #expect(resolved.lastPathComponent != ".")
            #expect(resolved.lastPathComponent != "..")
        }

        // Downloading a hostile traversal ID must also be refused before any network request.
        do {
            _ = try await manager.download(modelID: "../../etc/passwd") { _ in }
            Issue.record("Expected SuperdiveError.refused for path-traversal model ID")
        } catch let error as SuperdiveError {
            guard case .refused = error else {
                Issue.record("Expected .refused, got \(error)")
                return
            }
        }
    }
}
