import Foundation
import HuggingFace
import MLXHuggingFace
import MLXLMCommon
import MLXVLM
import SuperdiveCore
import Synchronization
import Tokenizers

/// Manages downloading, local storage, validation, and GPU-resident caching of native Apple Silicon MLX VLM models.
public actor MLXModelManager {
    /// Default on-disk root directory (`~/Library/Application Support/Superdive/Models`).
    public static var defaultModelsRootURL: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Superdive", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    /// Snapshot file globs downloaded from Hugging Face model repositories.
    public static let downloadPatterns: [String] = [
        "*.safetensors",
        "*.json",
        "*.txt",
        "*.model",
        "*.tiktoken",
        "*.jinja",
    ]

    /// Hidden marker file written while a download is in progress so partial shards never appear ready.
    static let incompleteMarkerFilename = ".superdive-downloading"

    /// Root directory where downloaded model folders are stored.
    public nonisolated let modelsRootURL: URL

    private let hubClient: HubClient
    private let maxLoadedModels: Int

    private struct LoadedEntry {
        let modelID: String
        let container: ModelContainer
    }

    private struct ActiveDownload {
        let id: UUID
        let task: Task<URL, Error>
        let broadcaster: ProgressBroadcaster
        var subscribers: Set<UUID>
    }

    private struct ActiveLoad {
        let id: UUID
        let task: Task<ModelContainer, Error>
        let broadcaster: ProgressBroadcaster
    }

    /// Most-recently-used order (oldest at index 0, newest at end).
    private var loadedContainers: [LoadedEntry] = []
    private var activeDownloads: [String: ActiveDownload] = [:]
    private var inFlightLoads: [String: ActiveLoad] = [:]
    /// In-memory cache for `isModelDownloaded` (GPU-resident fast path + verified weights path) so
    /// `ResilientReflexes` avoids recursive `FileManager.enumerator` walks on every reflex.
    private nonisolated let downloadCache = DownloadStatusCache()

    /// Creates a model manager storing checkpoints under `modelsRootURL`.
    ///
    /// Uses `HubClient(cache: nil)` by default so `downloadSnapshot` writes files directly into
    /// `modelsRootURL` without keeping a second multi-gigabyte duplicate in `~/.cache/huggingface/hub`.
    public init(
        modelsRootURL: URL = MLXModelManager.defaultModelsRootURL,
        hubClient: HubClient = HubClient(cache: nil),
        maxLoadedModels: Int = 2
    ) {
        self.modelsRootURL = modelsRootURL.standardizedFileURL
        self.hubClient = hubClient
        self.maxLoadedModels = max(1, maxLoadedModels)
    }

    // MARK: - Local Disk Layout & Inspection

    /// Returns the local directory for `modelID`, guaranteed to stay strictly inside `modelsRootURL`.
    public nonisolated func modelDirectory(for modelID: String) -> URL {
        let sanitized = LocalVisionSettings.sanitizedModelDirectoryName(for: modelID)
        let candidate = modelsRootURL
            .appendingPathComponent(sanitized, isDirectory: true)
            .standardizedFileURL

        let rootPath = modelsRootURL.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        if candidate.path.hasPrefix(rootPrefix)
            && candidate.deletingLastPathComponent().standardizedFileURL == modelsRootURL.standardizedFileURL
        {
            return candidate
        }
        return modelsRootURL.appendingPathComponent("unknown-model", isDirectory: true).standardizedFileURL
    }

    /// Returns `true` only when the local directory exists, has no incomplete-download marker,
    /// contains `config.json`, and contains at least one non-empty `.safetensors` file.
    /// Fast-paths GPU-resident models (0 syscalls) and cached weights paths (O(1) stat checks, no directory walk).
    public nonisolated func isModelDownloaded(_ modelID: String) -> Bool {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if downloadCache.isLoaded(trimmed) {
            return true
        }
        let directory = modelDirectory(for: trimmed)
        if let cachedPath = downloadCache.cachedWeightsPath(for: trimmed),
           Self.verifyCachedModelFiles(in: directory, weightsPath: cachedPath)
        {
            return true
        }
        if let weightsPath = Self.findCompleteModelWeightsPath(in: directory) {
            downloadCache.setWeightsPath(weightsPath, for: trimmed)
            return true
        }
        downloadCache.invalidate(trimmed)
        return false
    }

    /// Filters `candidates` to the subset that is completely downloaded on disk.
    public nonisolated func downloadedModelIDs(checking candidates: [String]) -> Set<String> {
        Set(candidates.filter { isModelDownloaded($0) })
    }

    /// Recursively sums the size in bytes of all regular files stored inside `modelDirectory(for:)`.
    public nonisolated func diskUsageBytes(for modelID: String) -> Int64 {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        return Self.directoryByteCount(at: modelDirectory(for: trimmed))
    }

    /// IDs of models currently resident in GPU memory.
    public var loadedModelIDs: Set<String> {
        Set(loadedContainers.map(\.modelID))
    }

    // MARK: - Downloading

    /// Downloads `modelID` from Hugging Face into `modelDirectory(for:)` while streaming progress.
    ///
    /// Concurrent calls for the same `modelID` share a single underlying snapshot download and
    /// receive the same live progress stream.
    public func download(
        modelID: String,
        onProgress: @escaping @Sendable (LocalVisionModelProgress) -> Void
    ) async throws -> URL {
        let trimmedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let repoID = Self.validatedRepoID(from: trimmedID) else {
            throw SuperdiveError.refused(
                "Invalid Hugging Face model ID '\(modelID)'. Expected 'namespace/name'."
            )
        }

        // If a cancelled download for this model is still cleaning up on disk, wait before starting fresh.
        if let existing = activeDownloads[trimmedID], existing.task.isCancelled {
            _ = try? await existing.task.value
        }

        // Already downloaded and valid on disk — return immediately without hitting the network.
        if activeDownloads[trimmedID] == nil, isModelDownloaded(trimmedID) {
            let directory = modelDirectory(for: trimmedID)
            let bytes = diskUsageBytes(for: trimmedID)
            let displayName = Self.displayName(for: trimmedID)
            onProgress(LocalVisionModelProgress(
                modelID: trimmedID,
                phase: .ready,
                fractionCompleted: 1.0,
                completedBytes: bytes,
                totalBytes: bytes,
                statusText: "\(displayName) ready",
                errorMessage: nil
            ))
            return directory
        }

        let active: ActiveDownload
        let listenerID: UUID
        if var existing = activeDownloads[trimmedID] {
            listenerID = existing.broadcaster.add(onProgress, replayLatest: true)
            existing.subscribers.insert(listenerID)
            activeDownloads[trimmedID] = existing
            active = existing
        } else {
            let taskID = UUID()
            let broadcaster = ProgressBroadcaster()
            listenerID = broadcaster.add(onProgress, replayLatest: false)
            let destinationDir = modelDirectory(for: trimmedID)
            let client = hubClient
            let expectedBytes = Self.expectedTotalBytes(for: trimmedID)
            let displayName = Self.displayName(for: trimmedID)

            let task: Task<URL, Error> = Task.detached(priority: Task.currentPriority) { [self] in
                do {
                    let url = try await Self.performSnapshotDownload(
                        modelID: trimmedID,
                        repoID: repoID,
                        displayName: displayName,
                        expectedBytes: expectedBytes,
                        destinationDir: destinationDir,
                        hubClient: client,
                        broadcaster: broadcaster
                    )
                    await self.finishDownload(for: trimmedID, taskID: taskID)
                    return url
                } catch {
                    await self.finishDownload(for: trimmedID, taskID: taskID)
                    throw error
                }
            }

            let created = ActiveDownload(
                id: taskID,
                task: task,
                broadcaster: broadcaster,
                subscribers: [listenerID]
            )
            activeDownloads[trimmedID] = created
            active = created
        }

        let taskID = active.id
        let task = active.task

        return try await withTaskCancellationHandler {
            do {
                let url = try await task.value
                releaseDownloadSubscriber(
                    for: trimmedID,
                    taskID: taskID,
                    listenerID: listenerID,
                    wasCancelled: false
                )
                return url
            } catch {
                releaseDownloadSubscriber(
                    for: trimmedID,
                    taskID: taskID,
                    listenerID: listenerID,
                    wasCancelled: Task.isCancelled
                )
                throw error
            }
        } onCancel: {
            Task {
                await self.releaseDownloadSubscriber(
                    for: trimmedID,
                    taskID: taskID,
                    listenerID: listenerID,
                    wasCancelled: true
                )
            }
        }
    }

    /// Cancels an active download for `modelID`, if one is running.
    public func cancelDownload(modelID: String) {
        let trimmedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        activeDownloads[trimmedID]?.task.cancel()
    }

    /// Cancels all active model downloads.
    public func cancelAllDownloads() {
        for active in activeDownloads.values {
            active.task.cancel()
        }
    }

    // MARK: - GPU Model Loading & Caching

    /// Loads `modelID` from its local on-disk directory into GPU memory, caching up to 2 containers (LRU).
    ///
    /// Never performs a network download: throws `SuperdiveError.refused` if the model isn't downloaded yet.
    public func loadContainer(
        for modelID: String,
        onProgress: (@Sendable (LocalVisionModelProgress) -> Void)? = nil
    ) async throws -> ModelContainer {
        try Task.checkCancellation()
        let trimmedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = Self.displayName(for: trimmedID)

        if let existingIndex = loadedContainers.firstIndex(where: { $0.modelID == trimmedID }) {
            let entry = loadedContainers.remove(at: existingIndex)
            loadedContainers.append(entry)
            let bytes = diskUsageBytes(for: trimmedID)
            onProgress?(LocalVisionModelProgress(
                modelID: trimmedID,
                phase: .ready,
                fractionCompleted: 1.0,
                completedBytes: bytes,
                totalBytes: bytes,
                statusText: "\(displayName) ready",
                errorMessage: nil
            ))
            return entry.container
        }

        guard !trimmedID.isEmpty, isModelDownloaded(trimmedID) else {
            throw SuperdiveError.refused(
                "Local vision model \(trimmedID.isEmpty ? modelID : trimmedID) isn't downloaded yet."
            )
        }

        let active: ActiveLoad
        let listenerID: UUID?
        if let existing = inFlightLoads[trimmedID], !existing.task.isCancelled {
            listenerID = onProgress.map { existing.broadcaster.add($0, replayLatest: true) }
            active = existing
        } else {
            // Evict oldest resident model(s) before allocating weights for the new one.
            while loadedContainers.count >= maxLoadedModels {
                let evicted = loadedContainers.removeFirst()
                downloadCache.unmarkLoaded(evicted.modelID)
            }

            let taskID = UUID()
            let broadcaster = ProgressBroadcaster()
            listenerID = onProgress.map { broadcaster.add($0, replayLatest: false) }
            let localDir = modelDirectory(for: trimmedID)
            let totalBytes = max(diskUsageBytes(for: trimmedID), Self.expectedTotalBytes(for: trimmedID))
            let configuration = Self.localConfiguration(for: trimmedID, directory: localDir)

            broadcaster.send(LocalVisionModelProgress(
                modelID: trimmedID,
                phase: .loadingGPU,
                fractionCompleted: 0.0,
                completedBytes: 0,
                totalBytes: totalBytes,
                statusText: "Loading \(displayName) onto GPU…",
                errorMessage: nil
            ))

            let task: Task<ModelContainer, Error> = Task.detached(priority: Task.currentPriority) { [self] in
                do {
                    let container = try await Self.loadVLMContainer(
                        modelID: trimmedID,
                        displayName: displayName,
                        totalBytes: totalBytes,
                        configuration: configuration,
                        broadcaster: broadcaster
                    )
                    await self.finishLoad(
                        for: trimmedID,
                        taskID: taskID,
                        container: container,
                        displayName: displayName,
                        totalBytes: totalBytes,
                        broadcaster: broadcaster
                    )
                    return container
                } catch {
                    await self.failLoad(
                        for: trimmedID,
                        taskID: taskID,
                        error: error,
                        totalBytes: totalBytes,
                        broadcaster: broadcaster
                    )
                    throw error
                }
            }

            let created = ActiveLoad(id: taskID, task: task, broadcaster: broadcaster)
            inFlightLoads[trimmedID] = created
            active = created
        }

        defer {
            if let listenerID {
                active.broadcaster.remove(listenerID)
            }
        }

        return try await CancellableLoadWaiter().wait(for: active.task)
    }

    /// Preloads `modelID` into GPU memory and runs a best-effort 1-token dummy pass so Metal shaders and
    /// allocator pools are hot before the first live inference call.
    public func warmUp(
        modelID: String,
        onProgress: (@Sendable (LocalVisionModelProgress) -> Void)? = nil
    ) async throws {
        let container = try await loadContainer(for: modelID, onProgress: onProgress)
        await Self.warmMetalShaders(container: container)
    }

    /// Releases all GPU-resident `ModelContainer` instances and cancels any in-flight loads.
    public func unloadAll() {
        for active in inFlightLoads.values {
            active.task.cancel()
        }
        inFlightLoads.removeAll()
        loadedContainers.removeAll()
        downloadCache.clearLoaded()
    }

    /// Evicts `modelID` from GPU memory, cancels any active transfer/load, and removes its files from disk.
    public func deleteModel(_ modelID: String) async throws {
        let trimmedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)

        if let activeDownload = activeDownloads[trimmedID] {
            activeDownload.task.cancel()
            _ = try? await activeDownload.task.value
        }
        if let activeLoad = inFlightLoads.removeValue(forKey: trimmedID) {
            activeLoad.task.cancel()
            _ = try? await activeLoad.task.value
        }
        loadedContainers.removeAll { $0.modelID == trimmedID }
        downloadCache.invalidate(trimmedID)

        guard !trimmedID.isEmpty else { return }
        let directory = modelDirectory(for: trimmedID)
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: directory.path) {
            try fileManager.removeItem(at: directory)
        }
    }

    // MARK: - Actor State Helpers

    private func releaseDownloadSubscriber(
        for modelID: String,
        taskID: UUID,
        listenerID: UUID,
        wasCancelled: Bool
    ) {
        guard var active = activeDownloads[modelID], active.id == taskID else { return }
        active.broadcaster.remove(listenerID)
        active.subscribers.remove(listenerID)
        activeDownloads[modelID] = active
        if wasCancelled && active.subscribers.isEmpty {
            active.task.cancel()
        }
    }

    private func finishDownload(for modelID: String, taskID: UUID) {
        if activeDownloads[modelID]?.id == taskID {
            activeDownloads.removeValue(forKey: modelID)
        }
        downloadCache.invalidate(modelID)
    }

    private func finishLoad(
        for modelID: String,
        taskID: UUID,
        container: ModelContainer,
        displayName: String,
        totalBytes: Int64,
        broadcaster: ProgressBroadcaster
    ) {
        guard inFlightLoads[modelID]?.id == taskID else {
            return
        }
        inFlightLoads.removeValue(forKey: modelID)
        loadedContainers.removeAll { $0.modelID == modelID }
        while loadedContainers.count >= maxLoadedModels {
            let evicted = loadedContainers.removeFirst()
            downloadCache.unmarkLoaded(evicted.modelID)
        }
        loadedContainers.append(LoadedEntry(modelID: modelID, container: container))
        downloadCache.markLoaded(modelID)

        broadcaster.send(LocalVisionModelProgress(
            modelID: modelID,
            phase: .ready,
            fractionCompleted: 1.0,
            completedBytes: totalBytes,
            totalBytes: totalBytes,
            statusText: "\(displayName) ready",
            errorMessage: nil
        ))
    }

    private func failLoad(
        for modelID: String,
        taskID: UUID,
        error: Error,
        totalBytes: Int64,
        broadcaster: ProgressBroadcaster
    ) {
        if inFlightLoads[modelID]?.id == taskID {
            inFlightLoads.removeValue(forKey: modelID)
        }
        if !(error is CancellationError) {
            broadcaster.send(LocalVisionModelProgress(
                modelID: modelID,
                phase: .failed,
                fractionCompleted: 0.0,
                completedBytes: 0,
                totalBytes: totalBytes,
                statusText: "Failed to load model",
                errorMessage: error.localizedDescription
            ))
        }
    }

    // MARK: - Off-Actor Execution & Filesystem Helpers

    private nonisolated static func performSnapshotDownload(
        modelID: String,
        repoID: Repo.ID,
        displayName: String,
        expectedBytes: Int64,
        destinationDir: URL,
        hubClient: HubClient,
        broadcaster: ProgressBroadcaster
    ) async throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let markerURL = destinationDir.appendingPathComponent(incompleteMarkerFilename)
        fileManager.createFile(atPath: markerURL.path, contents: Data("downloading".utf8))

        broadcaster.send(LocalVisionModelProgress(
            modelID: modelID,
            phase: .downloading,
            fractionCompleted: 0.0,
            completedBytes: 0,
            totalBytes: expectedBytes,
            statusText: "Downloading \(displayName)…",
            errorMessage: nil
        ))

        do {
            try Task.checkCancellation()

            let resolvedURL = try await hubClient.downloadSnapshot(
                of: repoID,
                kind: .model,
                to: destinationDir,
                revision: "main",
                matching: downloadPatterns,
                progressHandler: { @MainActor progress in
                    let rawFraction = progress.fractionCompleted
                    let fraction = rawFraction.isFinite ? min(max(rawFraction, 0.0), 1.0) : 0.0
                    let rawTotal = progress.totalUnitCount
                    let rawCompleted = progress.completedUnitCount

                    let totalBytes: Int64
                    let completedBytes: Int64
                    if rawTotal > 1_024 {
                        totalBytes = rawTotal
                        completedBytes = min(max(rawCompleted, 0), rawTotal)
                    } else {
                        totalBytes = expectedBytes
                        completedBytes = Int64(Double(expectedBytes) * fraction)
                    }

                    let percent = Int((fraction * 100.0).rounded())
                    let statusText: String
                    if totalBytes > 0 {
                        let completedText = Self.formatByteCount(completedBytes)
                        let totalText = Self.formatByteCount(totalBytes)
                        statusText = "Downloading \(displayName) — \(completedText) / \(totalText) (\(percent)%)"
                    } else {
                        statusText = "Downloading \(displayName) (\(percent)%)"
                    }

                    broadcaster.send(LocalVisionModelProgress(
                        modelID: modelID,
                        phase: .downloading,
                        fractionCompleted: fraction,
                        completedBytes: completedBytes,
                        totalBytes: totalBytes,
                        statusText: statusText,
                        errorMessage: nil
                    ))
                }
            )

            try Task.checkCancellation()

            try? fileManager.removeItem(at: markerURL)

            guard hasCompleteModelFiles(in: resolvedURL) else {
                try? fileManager.removeItem(at: destinationDir)
                throw SuperdiveError.refused(
                    "Downloaded files for \(modelID) are incomplete (missing config.json or weights)."
                )
            }

            let finalBytes = max(directoryByteCount(at: resolvedURL), expectedBytes)
            broadcaster.send(LocalVisionModelProgress(
                modelID: modelID,
                phase: .ready,
                fractionCompleted: 1.0,
                completedBytes: finalBytes,
                totalBytes: finalBytes,
                statusText: "\(displayName) downloaded",
                errorMessage: nil
            ))

            return resolvedURL
        } catch {
            try? fileManager.removeItem(at: markerURL)
            try? fileManager.removeItem(at: destinationDir)

            if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
                broadcaster.send(LocalVisionModelProgress(
                    modelID: modelID,
                    phase: .notDownloaded,
                    fractionCompleted: 0.0,
                    completedBytes: 0,
                    totalBytes: expectedBytes,
                    statusText: "Download cancelled",
                    errorMessage: nil
                ))
                throw CancellationError()
            }

            broadcaster.send(LocalVisionModelProgress(
                modelID: modelID,
                phase: .failed,
                fractionCompleted: 0.0,
                completedBytes: 0,
                totalBytes: expectedBytes,
                statusText: "Download failed",
                errorMessage: error.localizedDescription
            ))
            throw error
        }
    }

    private nonisolated static func loadVLMContainer(
        modelID: String,
        displayName: String,
        totalBytes: Int64,
        configuration: ModelConfiguration,
        broadcaster: ProgressBroadcaster
    ) async throws -> ModelContainer {
        try await VLMModelFactory.shared.loadContainer(
            from: LocalOnlyDownloader(),
            using: #huggingFaceTokenizerLoader(),
            configuration: configuration,
            progress: .weights { progress in
                let rawFraction = progress.fractionCompleted
                let fraction = rawFraction.isFinite ? min(max(rawFraction, 0.0), 1.0) : 0.0
                let total = progress.totalUnitCount > 0 ? progress.totalUnitCount : totalBytes
                let completed = progress.totalUnitCount > 0
                    ? min(max(progress.completedUnitCount, 0), total)
                    : Int64(Double(total) * fraction)
                let percent = Int((fraction * 100.0).rounded())

                broadcaster.send(LocalVisionModelProgress(
                    modelID: modelID,
                    phase: .loadingGPU,
                    fractionCompleted: fraction,
                    completedBytes: completed,
                    totalBytes: total,
                    statusText: "Loading \(displayName) onto GPU (\(percent)%)…",
                    errorMessage: nil
                ))
            }
        )
    }

    private nonisolated static func localConfiguration(
        for modelID: String,
        directory: URL
    ) -> ModelConfiguration {
        if VLMModelFactory.shared.contains(id: modelID) {
            let registered = VLMModelFactory.shared.configuration(id: modelID)
            return ModelConfiguration(
                directory: directory,
                defaultPrompt: registered.defaultPrompt,
                extraEOSTokens: registered.extraEOSTokens,
                stopStrings: registered.stopStrings,
                eosTokenIds: registered.eosTokenIds,
                toolCallFormat: registered.toolCallFormat,
                reasoningConfig: registered.reasoningConfig,
                messageGenerator: registered.messageGenerator,
                generationConfig: registered.generationConfig
            )
        }

        let lowered = modelID.lowercased()
        let inferredEOSTokens: Set<String>
        if lowered.contains("qwen") || lowered.contains("ui-tars") {
            inferredEOSTokens = ["<|im_end|>"]
        } else if lowered.contains("gemma-4") || lowered.contains("gemma4") {
            inferredEOSTokens = ["<turn|>"]
        } else if lowered.contains("gemma-3") || lowered.contains("gemma3") {
            inferredEOSTokens = ["<end_of_turn>"]
        } else {
            inferredEOSTokens = []
        }

        return ModelConfiguration(
            directory: directory,
            extraEOSTokens: inferredEOSTokens
        )
    }

    private nonisolated static func warmMetalShaders(container: ModelContainer) async {
        guard !Task.isCancelled else { return }
        do {
            try await MLXVisionEngine.gpuGate.acquire()
            defer { MLXVisionEngine.gpuGate.release() }
            guard !Task.isCancelled else { return }
            var parameters = GenerateParameters(maxTokens: 1, temperature: 0)
            parameters.prefill.stepSize = 2048
            let session = ChatSession(
                container,
                generateParameters: parameters,
                additionalContext: ["enable_thinking": false]
            )
            for try await _ in session.streamDetails(to: "ok", images: []) {
                break
            }
        } catch {
            // Best-effort warm pass; safe no-op if cancelled or unsupported.
        }
    }

    private nonisolated static func hasCompleteModelFiles(in directory: URL) -> Bool {
        findCompleteModelWeightsPath(in: directory) != nil
    }

    private nonisolated static func verifyCachedModelFiles(in directory: URL, weightsPath: String) -> Bool {
        let fileManager = FileManager.default
        let markerPath = directory.appendingPathComponent(incompleteMarkerFilename).path
        if fileManager.fileExists(atPath: markerPath) {
            return false
        }
        let configPath = directory.appendingPathComponent("config.json").path
        var configIsDir: ObjCBool = false
        guard fileManager.fileExists(atPath: configPath, isDirectory: &configIsDir),
              !configIsDir.boolValue else {
            return false
        }
        let weightsURL = URL(fileURLWithPath: weightsPath)
        guard let values = try? weightsURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize,
              size > 0 else {
            return false
        }
        return true
    }

    private nonisolated static func findCompleteModelWeightsPath(in directory: URL) -> String? {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return nil
        }

        let markerURL = directory.appendingPathComponent(incompleteMarkerFilename)
        if fileManager.fileExists(atPath: markerURL.path) {
            return nil
        }

        let configURL = directory.appendingPathComponent("config.json")
        var configIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: configURL.path, isDirectory: &configIsDirectory),
              !configIsDirectory.boolValue else {
            return nil
        }

        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension.lowercased() == "safetensors" else { continue }
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize,
                  size > 0 else {
                continue
            }
            return fileURL.path
        }

        return nil
    }

    private nonisolated static func directoryByteCount(at directory: URL) -> Int64 {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return 0
        }

        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }

    private nonisolated static func validatedRepoID(from modelID: String) -> Repo.ID? {
        let parts = modelID.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let namespace = String(parts[0])
        let name = String(parts[1])
        guard !namespace.isEmpty, !name.isEmpty,
              namespace != ".", namespace != "..",
              name != ".", name != "..",
              !namespace.contains(".."), !name.contains(".."),
              !namespace.contains("\\"), !name.contains("\\") else {
            return nil
        }
        return Repo.ID(namespace: namespace, name: name)
    }

    private nonisolated static func displayName(for modelID: String) -> String {
        if let preset = LocalVisionModelPreset.find(id: modelID) {
            return preset.shortName
        }
        if let slash = modelID.lastIndex(of: "/") {
            let tail = String(modelID[modelID.index(after: slash)...])
            if !tail.isEmpty {
                return tail
            }
        }
        return modelID
    }

    private nonisolated static func expectedTotalBytes(for modelID: String) -> Int64 {
        LocalVisionModelPreset.find(id: modelID)?.approximateBytes
            ?? LocalVisionSettings.defaultUnknownModelBytes
    }

    private nonisolated static func formatByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}

// MARK: - Supporting Types

/// Refuses any accidental network download during local-only container loading.
private struct LocalOnlyDownloader: MLXLMCommon.Downloader {
    func download(
        id: String,
        revision: String?,
        matching patterns: [String],
        useLatest: Bool,
        progressHandler: @Sendable @escaping (Progress) -> Void
    ) async throws -> URL {
        throw SuperdiveError.refused("Local vision model \(id) isn't downloaded yet.")
    }
}

/// Cancellation-responsive bridge around a shared GPU `ModelContainer` load task so Stop/cancel returns
/// immediately without blocking on multi-GB weight loading.
private final class CancellableLoadWaiter: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<ModelContainer, any Error>?
        var result: Result<ModelContainer, any Error>?
    }

    private let state = Mutex(State())

    func wait(for task: Task<ModelContainer, Error>) async throws -> ModelContainer {
        try Task.checkCancellation()
        let bridge = Task<Void, Never> {
            let result: Result<ModelContainer, any Error>
            do {
                result = .success(try await task.value)
            } catch {
                result = .failure(error)
            }
            self.finish(result)
        }
        defer { bridge.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<ModelContainer, any Error>? = state.withLock { s in
                    if let done = s.result { return done }
                    if Task.isCancelled {
                        s.result = .failure(CancellationError())
                        return .failure(CancellationError())
                    }
                    s.continuation = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            self.finish(.failure(CancellationError()))
        }
    }

    private func finish(_ result: Result<ModelContainer, any Error>) {
        let continuation: CheckedContinuation<ModelContainer, any Error>? = state.withLock { s in
            guard s.result == nil else { return nil }
            s.result = result
            let c = s.continuation
            s.continuation = nil
            return c
        }
        continuation?.resume(with: result)
    }
}

/// Thread-safe in-memory cache of GPU-resident models and verified `.safetensors` file paths.
private final class DownloadStatusCache: Sendable {
    private struct State: Sendable {
        var loadedIDs: Set<String> = []
        var weightsPathByID: [String: String] = [:]
    }

    private let state = Mutex(State())

    func isLoaded(_ modelID: String) -> Bool {
        state.withLock { $0.loadedIDs.contains(modelID) }
    }

    func markLoaded(_ modelID: String) {
        state.withLock { _ = $0.loadedIDs.insert(modelID) }
    }

    func unmarkLoaded(_ modelID: String) {
        state.withLock { _ = $0.loadedIDs.remove(modelID) }
    }

    func clearLoaded() {
        state.withLock { $0.loadedIDs.removeAll() }
    }

    func cachedWeightsPath(for modelID: String) -> String? {
        state.withLock { $0.weightsPathByID[modelID] }
    }

    func setWeightsPath(_ path: String, for modelID: String) {
        state.withLock { $0.weightsPathByID[modelID] = path }
    }

    func invalidate(_ modelID: String) {
        state.withLock { s in
            s.loadedIDs.remove(modelID)
            s.weightsPathByID.removeValue(forKey: modelID)
        }
    }
}

/// Thread-safe fan-out broadcaster for deduplicated download and GPU-load progress callbacks.
private final class ProgressBroadcaster: Sendable {
    private struct State: Sendable {
        var handlers: [UUID: @Sendable (LocalVisionModelProgress) -> Void] = [:]
        var latest: LocalVisionModelProgress?
    }

    private let state = Mutex<State>(State())

    func add(
        _ handler: @escaping @Sendable (LocalVisionModelProgress) -> Void,
        replayLatest: Bool
    ) -> UUID {
        let id = UUID()
        let latest = state.withLock { state -> LocalVisionModelProgress? in
            state.handlers[id] = handler
            return replayLatest ? state.latest : nil
        }
        if let latest {
            handler(latest)
        }
        return id
    }

    func remove(_ id: UUID) {
        state.withLock { _ = $0.handlers.removeValue(forKey: id) }
    }

    func send(_ progress: LocalVisionModelProgress) {
        let snapshot = state.withLock { state -> [@Sendable (LocalVisionModelProgress) -> Void] in
            state.latest = progress
            return Array(state.handlers.values)
        }
        for handler in snapshot {
            handler(progress)
        }
    }
}
