import Foundation

/// A file in the Downloads folder, as far as a watch needs to know it.
public struct DownloadedFile: Sendable, Equatable {
    public var name: String
    public var size: Int64
    public var changed: Date

    public init(name: String, size: Int64, changed: Date) {
        self.name = name
        self.size = size
        self.changed = changed
    }

    static let partial = [".crdownload", ".download", ".part", ".partial", ".opdownload", ".aria2"]

    /// A file a browser is still writing, by the name it gives it.
    var isPartial: Bool {
        let name = name.lowercased()
        return Self.partial.contains(where: name.hasSuffix)
    }
}

/// Lists the files in the Downloads folder. Throws `WatchBlind.notAllowed` when macOS doesn't let Superdive look.
public protocol DownloadsListing: Sendable {
    func files() async throws -> [DownloadedFile]
}

/// Tells a finished download from the files that were there before.
public struct DownloadsTally: Sendable, Equatable {
    /// A download that finished this shortly before the user asked is the one they mean.
    static let justNow: TimeInterval = 120
    /// A browser moves the finished file into place a moment after the unfinished one goes.
    static let settling: TimeInterval = 4

    public enum Change: Sendable, Equatable {
        case none
        case finished(String)
        /// The unfinished file went away and no finished one came.
        case gaveUp
    }

    /// "The downloads are done": every one of them, not the first.
    private let waitsForAll: Bool
    private var before: Set<String>
    private var partials: Set<String>
    private var candidate: DownloadedFile?
    private var goneSince: Date?
    /// A new file is there; the next look tells whether it is all of it.
    private(set) var isSettling = false

    /// The files as the watch begins.
    public init(_ files: [DownloadedFile], waitsForAll: Bool = false) {
        self.waitsForAll = waitsForAll
        let partials = files.filter(\.isPartial).map(\.name)
        self.partials = Set(partials)
        // Firefox puts an empty "film.mp4" beside "film.mp4.part": that one isn't done.
        before = Set(files.map(\.name)).subtracting(files.filter { Self.isPending($0, partials: partials) }.map(\.name))
    }

    /// Whether what `app` downloads lands in the folder: a browser's does, another app shows its own in its window.
    public static func isUsed(by app: String?) -> Bool { SendApps.isBrowser(app) }

    /// Whether anything is being downloaded.
    public var isDownloading: Bool { !partials.isEmpty }

    public static func finishedJustNow(_ files: [DownloadedFile], now: Date) -> String? {
        finished(files) { now.timeIntervalSince($0) < justNow }
    }

    /// The newest finished file that got there while a watch was on: one that Superdive, closed meanwhile, didn't see come.
    public static func finished(_ files: [DownloadedFile], from start: Date, until end: Date) -> String? {
        guard start <= end else { return nil }
        return finished(files) { (start...end).contains($0) }
    }

    private static func finished(_ files: [DownloadedFile], when counts: (Date) -> Bool) -> String? {
        let partials = files.filter(\.isPartial).map(\.name)
        return files.filter { !$0.isPartial && $0.size > 0 && !isPending($0, partials: partials) && counts($0.changed) }
            .max { $0.changed < $1.changed }?.name
    }

    private static func isPending(_ file: DownloadedFile, partials: [String]) -> Bool {
        partials.contains { $0 != file.name && $0.hasPrefix(file.name + ".") }
    }

    public mutating func take(_ files: [DownloadedFile], now: Date) -> Change {
        let unfinished = files.filter(\.isPartial).map(\.name)
        let fresh = files.filter { !$0.isPartial && $0.size > 0 && !before.contains($0.name) && !Self.isPending($0, partials: unfinished) }
            .max { $0.changed < $1.changed }
        isSettling = fresh != nil && (unfinished.isEmpty || !waitsForAll)
        // Two looks at the same size: it is all there.
        if let fresh, fresh == candidate, isSettling { return .finished(fresh.name) }
        candidate = fresh
        if !unfinished.isEmpty { partials = Set(unfinished) }
        let gone = fresh == nil && unfinished.isEmpty && !partials.isEmpty
        guard gone else { goneSince = nil; return .none }
        let since = goneSince ?? now
        goneSince = since
        return now.timeIntervalSince(since) >= Self.settling ? .gaveUp : .none
    }
}

/// Waits for a download: free, on this Mac, and without looking at the screen.
public struct DownloadsLoop: Sendable {
    static let every: Duration = .seconds(2)

    public var until: Date
    public var folder: any DownloadsListing
    public var waitsForAll: Bool
    public var now: @Sendable () -> Date
    public var sleep: @Sendable (Duration) async throws -> Void

    public init(until: Date, folder: any DownloadsListing, waitsForAll: Bool = false, now: @escaping @Sendable () -> Date = { .now },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.until = until
        self.folder = folder
        self.waitsForAll = waitsForAll
        self.now = now
        self.sleep = sleep
    }

    /// The finished file's name with the end, when there is one. Nil when the watch was cancelled. `since`: when the watch
    /// began, for one that goes on after Superdive was closed.
    public func run(since start: Date? = nil) async -> (end: WatchEnd, file: String?)? {
        guard let first = try? await folder.files() else { return Task.isCancelled ? nil : (.notAllowed, nil) }
        var tally = DownloadsTally(first, waitsForAll: waitsForAll)
        if let start {
            // As while it watches: the first one that is done counts, unless all of them are waited for.
            if !waitsForAll || !tally.isDownloading, let name = DownloadsTally.finished(first, from: start, until: until) {
                return (.happened(already: false), name)
            }
        } else if !tally.isDownloading, let name = DownloadsTally.finishedJustNow(first, now: now()) {
            return (.happened(already: true), name)
        }
        var isBlind = false
        while !Task.isCancelled {
            if now() >= until, !tally.isSettling { return (isBlind ? .unseen : .expired, nil) }
            guard (try? await sleep(Self.every)) != nil else { break }
            guard let files = try? await folder.files() else {
                isBlind = true
                continue
            }
            isBlind = false
            switch tally.take(files, now: now()) {
            case .none: continue
            case .finished(let name): return (.happened(already: false), name)
            case .gaveUp: return (.gaveUp, nil)
            }
        }
        return nil
    }
}
