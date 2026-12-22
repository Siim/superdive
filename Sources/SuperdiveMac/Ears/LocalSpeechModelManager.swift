import CryptoKit
import Foundation
import Observation
import Synchronization
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import struct SuperdiveCore.InstalledLocalSpeechModel
import struct SuperdiveCore.LocalSpeechModelDescriptor
import struct SuperdiveCore.LocalSpeechModelManifest

/// Manages downloading, SHA-256 verification, local disk discovery, and optional read-only reuse of
/// Superscribe Lite's cached Zipformer speech models.
public final class LocalSpeechModelManager: Sendable {
    public static let shared = LocalSpeechModelManager()
    public static let manifestURL = URL(string: "https://d2clhfdhdi2mep.cloudfront.net/models/models.json")!

    private struct State {
        var catalog: [LocalSpeechModelDescriptor] = LocalSpeechModelDescriptor.builtInCatalog
        var installedIDs: Set<String> = []
        var installedDirectories: [String: URL] = [:]
        var progress: [String: Double] = [:]
        var lastError: String?
        var tasks: [String: Task<Void, Never>] = [:]
        /// The server's own list has replaced the built-in one.
        var listLoaded = false
        var observers: [UUID: @Sendable () -> Void] = [:]
    }

    private let root: URL
    private let fallbackRoots: [URL]
    private let loadList: @Sendable () async throws -> Data
    private let state = Mutex(State())

    /// Creates a manager storing downloaded models under `root` and optionally checking read-only
    /// `fallbackRoots`.
    ///
    /// When `root` is `nil`, uses `SUPERDIVE_SPEECH_MODELS_ROOT` if set, otherwise
    /// `~/Library/Application Support/Superdive/speech-models/`, and automatically checks
    /// `~/Library/Application Support/Superscribe/models/` as a read-only fallback unless
    /// `fallbackRoots` overrides it. When a custom `root` is provided (e.g. isolated unit tests),
    /// `fallbackRoots` defaults to empty so tests stay hermetic.
    ///
    /// Making one, and everything it says about models, stays on this Mac: only `refreshManifest()` and `download(_:)`
    /// ask a server, `loadList` for the list of models.
    public init(root: URL? = nil, fallbackRoots: [URL]? = nil,
                loadList: @escaping @Sendable () async throws -> Data = LocalSpeechModelManager.loadListFromServer) {
        self.loadList = loadList
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)

        if let root {
            self.root = root.standardizedFileURL
            self.fallbackRoots = (fallbackRoots ?? []).map(\.standardizedFileURL)
        } else {
            if let override = ProcessInfo.processInfo.environment["SUPERDIVE_SPEECH_MODELS_ROOT"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !override.isEmpty {
                self.root = URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
            } else {
                self.root = support.appendingPathComponent("Superdive/speech-models", isDirectory: true).standardizedFileURL
            }
            if let fallbackRoots {
                self.fallbackRoots = fallbackRoots.map(\.standardizedFileURL)
            } else {
                self.fallbackRoots = [
                    support.appendingPathComponent("Superscribe/models", isDirectory: true).standardizedFileURL
                ]
            }
        }

        try? FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        refreshInstalled()
    }

    // MARK: - Snapshots & Queries

    public func catalogSnapshot() -> [LocalSpeechModelDescriptor] {
        state.withLock { $0.catalog }
    }

    public func installedIDsSnapshot() -> Set<String> {
        state.withLock { $0.installedIDs }
    }

    public func progressSnapshot() -> [String: Double] {
        state.withLock { $0.progress }
    }

    public func lastErrorSnapshot() -> String? {
        state.withLock { $0.lastError }
    }

    public func isInstalled(_ id: String) -> Bool {
        state.withLock { $0.installedIDs.contains(id) }
    }

    public func isDownloading(_ id: String) -> Bool {
        state.withLock { $0.progress[id] != nil }
    }

    public func hasAnyInstalledModel() -> Bool {
        state.withLock { !$0.installedIDs.isEmpty }
    }

    public func installedModel(
        forLanguage primary: String?,
        secondary: String? = nil,
        preferredModelID: String? = nil
    ) -> InstalledLocalSpeechModel? {
        let snapshot = state.withLock {
            (catalog: $0.catalog, installedIDs: $0.installedIDs, directories: $0.installedDirectories)
        }
        guard let descriptor = LocalSpeechModelDescriptor.preferredModel(
            forLanguage: primary,
            secondary: secondary,
            preferredModelID: preferredModelID,
            in: snapshot.catalog,
            installedIDs: snapshot.installedIDs
        ) else {
            return nil
        }
        guard let dir = snapshot.directories[descriptor.id] else {
            return nil
        }
        return Self.resolveInstalledModel(descriptor: descriptor, in: dir)
    }

    public func preferredDescriptor(
        forLanguage primary: String?,
        secondary: String? = nil,
        preferredModelID: String? = nil
    ) -> LocalSpeechModelDescriptor? {
        LocalSpeechModelDescriptor.preferredModel(
            forLanguage: primary,
            secondary: secondary,
            preferredModelID: preferredModelID,
            in: catalogSnapshot(),
            installedIDs: nil
        )
    }

    // MARK: - Observers

    @discardableResult
    public func addObserver(_ observer: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.observers[id] = observer }
        return id
    }

    public func removeObserver(_ id: UUID) {
        _ = state.withLock { $0.observers.removeValue(forKey: id) }
    }

    private func notifyObservers() {
        let observers = state.withLock { Array($0.observers.values) }
        for observer in observers {
            observer()
        }
    }

    // MARK: - Discovery & Manifest

    public func refreshInstalled() {
        let catalog = state.withLock { $0.catalog }
        let searchRoots = [root] + fallbackRoots
        var ids: Set<String> = []
        var dirs: [String: URL] = [:]

        for descriptor in catalog {
            guard Self.isSafeModelID(descriptor.id) else { continue }
            for searchRoot in searchRoots {
                let dir = searchRoot.appendingPathComponent(descriptor.id, isDirectory: true)
                let marker = dir.appendingPathComponent("installed.json")
                guard FileManager.default.fileExists(atPath: marker.path) else { continue }
                let complete = descriptor.files.allSatisfy {
                    FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.name).path)
                }
                if complete, Self.resolveInstalledModel(descriptor: descriptor, in: dir) != nil {
                    ids.insert(descriptor.id)
                    dirs[descriptor.id] = dir
                    break
                }
            }
        }

        let changed = state.withLock { state -> Bool in
            let changed = state.installedIDs != ids || state.installedDirectories != dirs
            state.installedIDs = ids
            state.installedDirectories = dirs
            return changed
        }
        if changed {
            notifyObservers()
        }
    }

    public static func loadListFromServer() async throws -> Data {
        var request = URLRequest(url: manifestURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    /// Asks the download server for the current list of models. The server sees this Mac's IP address, so this runs only
    /// after the user did something that needs the list: chose On-Device speech, opened the list, or downloads a model.
    /// Never because a window is showing.
    public func refreshManifest() async {
        do {
            let data = try await loadList()
            let manifest = try JSONDecoder().decode(LocalSpeechModelManifest.self, from: data)
            guard !manifest.models.isEmpty else { return }

            let ordered = Self.orderCatalog(manifest.models)
            state.withLock { state in
                state.catalog = ordered
                state.listLoaded = true
            }
            refreshInstalled()
            notifyObservers()
        } catch {
            // Keep the built-in catalog silently when offline or unreachable.
        }
    }

    // MARK: - Download & Removal

    public func download(_ descriptor: LocalSpeechModelDescriptor) {
        guard Self.isSafeModelID(descriptor.id) else {
            state.withLock { $0.lastError = "Download failed: invalid model identifier." }
            notifyObservers()
            return
        }

        let shouldStart = state.withLock { state -> Bool in
            if state.installedIDs.contains(descriptor.id) || state.tasks[descriptor.id] != nil {
                return false
            }
            state.lastError = nil
            state.progress[descriptor.id] = 0
            return true
        }
        guard shouldStart else { return }

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.performDownload(self.asListed(descriptor))
                self.refreshInstalled()
            } catch is CancellationError {
                // Cancelled or removed while downloading.
            } catch {
                self.state.withLock { state in
                    state.lastError = "Download failed: \(error.localizedDescription)"
                }
            }
            self.state.withLock { state in
                state.progress.removeValue(forKey: descriptor.id)
                state.tasks.removeValue(forKey: descriptor.id)
            }
            self.notifyObservers()
        }

        state.withLock { state in
            if state.progress[descriptor.id] != nil {
                state.tasks[descriptor.id] = task
            }
        }
        notifyObservers()
    }

    /// `descriptor` as the server lists it now: the built-in list may name files that have been replaced since.
    private func asListed(_ descriptor: LocalSpeechModelDescriptor) async -> LocalSpeechModelDescriptor {
        if !state.withLock({ $0.listLoaded }) { await refreshManifest() }
        return state.withLock { $0.catalog.first { $0.id == descriptor.id } } ?? descriptor
    }

    public func cancelDownload(_ id: String) {
        let task = state.withLock { state -> Task<Void, Never>? in
            let existing = state.tasks.removeValue(forKey: id)
            state.progress.removeValue(forKey: id)
            return existing
        }
        task?.cancel()
        if task != nil {
            notifyObservers()
        }
    }

    public func remove(_ descriptor: LocalSpeechModelDescriptor) {
        let task = state.withLock { state -> Task<Void, Never>? in
            let existing = state.tasks.removeValue(forKey: descriptor.id)
            state.progress.removeValue(forKey: descriptor.id)
            return existing
        }
        task?.cancel()

        if Self.isSafeModelID(descriptor.id) {
            let dir = root.appendingPathComponent(descriptor.id, isDirectory: true).standardizedFileURL
            if dir.deletingLastPathComponent().standardizedFileURL == root {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        refreshInstalled()
        notifyObservers()
    }

    // MARK: - Internal Download Pipeline

    private func performDownload(_ descriptor: LocalSpeechModelDescriptor) async throws {
        let dir = root.appendingPathComponent(descriptor.id, isDirectory: true).standardizedFileURL
        guard dir.deletingLastPathComponent().standardizedFileURL == root else {
            throw LocalSpeechDownloadError.invalidModelID(descriptor.id)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let total = Double(max(descriptor.totalBytes, 1))
        var done: Int64 = 0

        for file in descriptor.files {
            try Task.checkCancellation()
            let safeName = URL(fileURLWithPath: file.name).lastPathComponent
            guard safeName == file.name, !safeName.isEmpty, safeName != ".", safeName != ".." else {
                throw LocalSpeechDownloadError.invalidFileName(file.name)
            }
            let destination = dir.appendingPathComponent(safeName)

            if FileManager.default.fileExists(atPath: destination.path) {
                let existingDigest = try await Task.detached(priority: .utility) {
                    try Self.sha256(of: destination)
                }.value
                if existingDigest == file.sha256.lowercased() {
                    done += file.bytes
                    updateProgress(for: descriptor.id, fraction: Double(done) / total, forceNotify: true)
                    continue
                }
            }

            let offset = done
            try await Self.fetch(file, to: destination) { [weak self] received in
                guard let self else { return }
                let fraction = min(0.999, Double(offset + received) / total)
                self.updateProgress(for: descriptor.id, fraction: fraction, forceNotify: false)
            }
            done += file.bytes
            updateProgress(for: descriptor.id, fraction: min(1.0, Double(done) / total), forceNotify: true)
        }

        try Task.checkCancellation()
        let marker = dir.appendingPathComponent("installed.json")
        let data = try JSONEncoder().encode(descriptor)
        try data.write(to: marker, options: .atomic)
    }

    private func updateProgress(for id: String, fraction: Double, forceNotify: Bool) {
        let clamped = max(0.0, min(1.0, fraction))
        let shouldNotify = state.withLock { state -> Bool in
            guard let previous = state.progress[id] else { return false }
            if !forceNotify && abs(clamped - previous) < 0.005 {
                return false
            }
            state.progress[id] = clamped
            return true
        }
        if shouldNotify {
            notifyObservers()
        }
    }

    private static func fetch(
        _ file: LocalSpeechModelDescriptor.File,
        to destination: URL,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 3600
        let delegate = DownloadDelegate(onProgress: onProgress)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let downloaded: URL = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.install(continuation: continuation)
                var request = URLRequest(url: file.url)
                request.cachePolicy = .reloadIgnoringLocalCacheData
                session.downloadTask(with: request).resume()
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
        defer { try? FileManager.default.removeItem(at: downloaded) }

        let digest = try await Task.detached(priority: .utility) {
            try Self.sha256(of: downloaded)
        }.value
        guard digest == file.sha256.lowercased() else {
            throw LocalSpeechDownloadError.checksumMismatch(file.name)
        }

        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: downloaded, to: destination)
        onProgress(file.bytes)
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private struct TransferState {
            var continuation: CheckedContinuation<URL, Error>?
            var finished = false
        }

        let onProgress: @Sendable (Int64) -> Void
        private let transfer = Mutex(TransferState())

        init(onProgress: @escaping @Sendable (Int64) -> Void) {
            self.onProgress = onProgress
        }

        func install(continuation: CheckedContinuation<URL, Error>) {
            transfer.withLock { $0.continuation = continuation }
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            onProgress(totalBytesWritten)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            let kept = FileManager.default.temporaryDirectory
                .appendingPathComponent("superdive-speech-model-\(UUID().uuidString)")
            let result: Result<URL, Error>
            do {
                if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                    throw URLError(.badServerResponse)
                }
                try FileManager.default.moveItem(at: location, to: kept)
                result = .success(kept)
            } catch {
                result = .failure(error)
            }

            let continuation = transfer.withLock { state -> CheckedContinuation<URL, Error>? in
                guard !state.finished else { return nil }
                state.finished = true
                let cont = state.continuation
                state.continuation = nil
                return cont
            }
            if let continuation {
                continuation.resume(with: result)
            } else if case .success(let orphaned) = result {
                try? FileManager.default.removeItem(at: orphaned)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let continuation = transfer.withLock { state -> CheckedContinuation<URL, Error>? in
                guard !state.finished else { return nil }
                state.finished = true
                let cont = state.continuation
                state.continuation = nil
                return cont
            }
            continuation?.resume(throwing: error ?? URLError(.unknown))
        }
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Helpers

    private static func isSafeModelID(_ id: String) -> Bool {
        guard !id.isEmpty, id != ".", id != ".." else { return false }
        return !id.contains("/") && !id.contains("\\") && !id.contains("..")
    }

    private static func resolveInstalledModel(
        descriptor: LocalSpeechModelDescriptor,
        in dir: URL
    ) -> InstalledLocalSpeechModel? {
        guard let encoder = descriptor.files.first(where: { $0.name.hasPrefix("encoder") }),
              let decoder = descriptor.files.first(where: { $0.name.hasPrefix("decoder") }),
              let joiner = descriptor.files.first(where: { $0.name.hasPrefix("joiner") }),
              let tokens = descriptor.file(named: "tokens.txt") else {
            return nil
        }
        return InstalledLocalSpeechModel(
            id: descriptor.id,
            encoder: dir.appendingPathComponent(encoder.name),
            decoder: dir.appendingPathComponent(decoder.name),
            joiner: dir.appendingPathComponent(joiner.name),
            tokens: dir.appendingPathComponent(tokens.name)
        )
    }

    private static func orderCatalog(_ models: [LocalSpeechModelDescriptor]) -> [LocalSpeechModelDescriptor] {
        let featured = [
            LocalSpeechModelDescriptor.defaultEnglishModelID,
            LocalSpeechModelDescriptor.estonianEnglishModelID,
        ]
        var head: [LocalSpeechModelDescriptor] = []
        var tail: [LocalSpeechModelDescriptor] = []
        for id in featured {
            if let match = models.first(where: { $0.id == id }) {
                head.append(match)
            }
        }
        let headIDs = Set(head.map(\.id))
        for model in models where !headIDs.contains(model.id) {
            tail.append(model)
        }
        return head + tail
    }
}

private enum LocalSpeechDownloadError: Error, LocalizedError {
    case checksumMismatch(String)
    case invalidModelID(String)
    case invalidFileName(String)

    var errorDescription: String? {
        switch self {
        case .checksumMismatch(let name): "\(name) did not match its SHA-256 checksum."
        case .invalidModelID(let id): "Invalid model identifier: \(id)."
        case .invalidFileName(let name): "Invalid model file name: \(name)."
        }
    }
}

/// Main-actor observable bridge over `LocalSpeechModelManager` for SwiftUI Settings and onboarding views.
@MainActor
@Observable
public final class LocalSpeechUIState {
    public private(set) var catalog: [LocalSpeechModelDescriptor]
    public private(set) var installedIDs: Set<String>
    public private(set) var progress: [String: Double]
    public private(set) var lastError: String?

    public var hasAnyInstalled: Bool { !installedIDs.isEmpty }
    public var isDownloadingAny: Bool { !progress.isEmpty }

    @ObservationIgnored private let manager: LocalSpeechModelManager
    @ObservationIgnored private let observerToken = Mutex<UUID?>(nil)

    public init(manager: LocalSpeechModelManager = .shared) {
        self.manager = manager
        self.catalog = manager.catalogSnapshot()
        self.installedIDs = manager.installedIDsSnapshot()
        self.progress = manager.progressSnapshot()
        self.lastError = manager.lastErrorSnapshot()

        let token = manager.addObserver { [weak self] in
            Task { @MainActor [weak self] in
                self?.syncFromManager()
            }
        }
        observerToken.withLock { $0 = token }
    }

    deinit {
        if let token = observerToken.withLock({ $0 }) {
            manager.removeObserver(token)
        }
    }

    public func isInstalled(_ id: String) -> Bool {
        installedIDs.contains(id)
    }

    public func isDownloading(_ id: String) -> Bool {
        progress[id] != nil
    }

    public func download(_ descriptor: LocalSpeechModelDescriptor) {
        manager.download(descriptor)
        syncFromManager()
    }

    public func cancelDownload(_ id: String) {
        manager.cancelDownload(id)
        syncFromManager()
    }

    public func remove(_ descriptor: LocalSpeechModelDescriptor) {
        manager.remove(descriptor)
        syncFromManager()
    }

    public func refreshManifest() async {
        await manager.refreshManifest()
        syncFromManager()
    }

    public func refresh() {
        manager.refreshInstalled()
        syncFromManager()
    }

    private func syncFromManager() {
        let nextCatalog = manager.catalogSnapshot()
        if catalog != nextCatalog {
            catalog = nextCatalog
        }
        let nextInstalled = manager.installedIDsSnapshot()
        if installedIDs != nextInstalled {
            installedIDs = nextInstalled
        }
        let nextProgress = manager.progressSnapshot()
        if progress != nextProgress {
            progress = nextProgress
        }
        let nextError = manager.lastErrorSnapshot()
        if lastError != nextError {
            lastError = nextError
        }
    }
}
