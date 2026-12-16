import Darwin
import Foundation
import Synchronization

/// Destination for local diagnostic records.
public protocol DiagnosticSink: Sendable {
    func record(_ record: DiagnosticRecord)
    func flush() async
    func flushSync()
}

extension DiagnosticSink {
    public func flush() async { flushSync() }
}

/// Local JSONL diagnostic log at `~/Library/Logs/Superdive/superdive.log`.
///
/// Guarantees:
/// - **Numbers and enums only**: accepts only `DiagnosticRecord`, which contains no `String` properties.
/// - **0600 permissions**: created atomically with `0600`, tightened via `fchmod`, never follows symlinks (`O_NOFOLLOW`),
///   and creates its private directory with `0700`.
/// - **1 MB × 5 rotation**: rotates at whole JSONL line boundaries once the active file would exceed `maxFileBytes`
///   (default 1 MB), keeping `maxFiles` total files (`superdive.log` plus `.1`…`.4`).
/// - **Flushed at least once a second**: buffered lines are flushed automatically within `flushInterval` (default 0.5 s,
///   strictly <= 1 s), immediately when the buffer reaches `immediateFlushBytes`, and synchronously on `flushSync()` / `deinit`.
/// - **Fail-silent and bounded**: disk errors (such as ENOSPC or EACCES) never throw or block tasks, and pending memory
///   is capped at `maxPendingLines`.
public final class DiagnosticLog: DiagnosticSink, Sendable {
    public static let defaultMaxFileBytes = 1 << 20
    public static let defaultMaxFiles = 5
    /// Flushes within half a second of any queued record, guaranteeing >= 1 flush/s even with OS timer coalescing.
    public static let defaultFlushInterval: Duration = .milliseconds(500)
    public static let filePermissions: mode_t = 0o600
    public static let directoryPermissions = 0o700

    public static func defaultURL(home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> URL {
        home.appendingPathComponent("Library/Logs/Superdive/superdive.log", isDirectory: false)
    }

    /// Process-wide log at `~/Library/Logs/Superdive/superdive.log`, shared by the menu bar app and the CLI.
    public static let shared = DiagnosticLog()

    public let fileURL: URL
    public let maxFileBytes: Int
    public let maxFiles: Int
    public let flushInterval: Duration
    private let immediateFlushBytes: Int
    private let maxPendingLines: Int

    private struct State: Sendable {
        var pending: [Data] = []
        var pendingBytes = 0
        var flushTask: Task<Void, Never>?
        var flushToken: UInt64 = 0
        var immediateFlushPending = false
    }

    /// Lock ordering: always acquire `ioLock` before `state` (and `record(_:)` only ever acquires `state`).
    /// This guarantees non-blocking appends, deadlock freedom, and strict FIFO disk write ordering.
    private let ioLock = Mutex<Void>(())
    private let state = Mutex(State())

    public init(url: URL = DiagnosticLog.defaultURL(),
                maxFileBytes: Int = DiagnosticLog.defaultMaxFileBytes,
                maxFiles: Int = DiagnosticLog.defaultMaxFiles,
                flushInterval: Duration = DiagnosticLog.defaultFlushInterval,
                immediateFlushBytes: Int = 64 * 1024,
                maxPendingLines: Int = 4096) {
        self.fileURL = url
        self.maxFileBytes = max(1, maxFileBytes)
        self.maxFiles = max(1, maxFiles)
        self.flushInterval = flushInterval > .zero ? flushInterval : .milliseconds(50)
        self.immediateFlushBytes = max(1, immediateFlushBytes)
        self.maxPendingLines = max(1, maxPendingLines)
    }

    deinit {
        let task = state.withLock { state -> Task<Void, Never>? in
            defer { state.flushTask = nil }
            return state.flushTask
        }
        task?.cancel()
        flushSync()
    }

    /// Buffers `record` as one JSONL line and schedules a flush within `flushInterval`. Never blocks on disk I/O.
    public func record(_ record: DiagnosticRecord) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var line = try? encoder.encode(record) else { return }
        line.append(0x0A) // '\n'

        enum Action {
            case none
            case flushNow
            case scheduleTimer(token: UInt64)
        }

        let action: Action = state.withLock { state in
            if state.pending.count >= maxPendingLines, let oldest = state.pending.first {
                state.pending.removeFirst()
                state.pendingBytes = max(0, state.pendingBytes - oldest.count)
            }
            state.pending.append(line)
            state.pendingBytes += line.count

            if state.pendingBytes >= immediateFlushBytes {
                if state.immediateFlushPending { return .none }
                state.immediateFlushPending = true
                return .flushNow
            }
            if state.flushTask == nil {
                state.flushToken &+= 1
                return .scheduleTimer(token: state.flushToken)
            }
            return .none
        }

        switch action {
        case .none:
            break
        case .flushNow:
            Task.detached(priority: .utility) { [weak self] in
                self?.flushSync()
            }
        case .scheduleTimer(let token):
            let interval = flushInterval
            let task = Task.detached(priority: .utility) { [weak self] in
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                self?.timerFired(token: token)
            }
            let shouldCancel = state.withLock { state -> Bool in
                guard state.flushToken == token, !state.pending.isEmpty else { return true }
                state.flushTask = task
                return false
            }
            if shouldCancel { task.cancel() }
        }
    }

    /// Flushes all buffered records to disk on a background utility task.
    public func flush() async {
        await Task.detached(priority: .utility) {
            self.flushSync()
        }.value
    }

    /// Synchronously drains and flushes all buffered records to disk, rotating as needed.
    public func flushSync() {
        ioLock.withLock { _ in
            let (lines, timerToCancel) = state.withLock { state -> ([Data], Task<Void, Never>?) in
                let drained = state.pending
                state.pending.removeAll(keepingCapacity: true)
                state.pendingBytes = 0
                state.immediateFlushPending = false
                let task = state.flushTask
                state.flushTask = nil
                state.flushToken &+= 1
                return (drained, task)
            }
            timerToCancel?.cancel()
            guard !lines.isEmpty else { return }
            writeBatchLocked(lines)
        }
    }

    private func timerFired(token: UInt64) {
        state.withLock { state in
            if state.flushToken == token {
                state.flushTask = nil
            }
        }
        flushSync()
    }

    /// URL for rotated archive `index` (`1` -> `superdive.log.1`, etc.).
    public func rotatedURL(_ index: Int) -> URL {
        URL(fileURLWithPath: fileURL.path + ".\(index)", isDirectory: false)
    }

    // MARK: - POSIX I/O & Rotation

    private func writeBatchLocked(_ lines: [Data]) {
        let directory = fileURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: Self.directoryPermissions]
            )
        }

        guard var active = openLockedActiveFile() else { return }
        defer {
            _ = Self.lockFile(active.fd, LOCK_UN)
            Darwin.close(active.fd)
        }

        var dirty = false
        for line in lines {
            if active.size > 0, active.size + Int64(line.count) > Int64(maxFileBytes) {
                if dirty {
                    _ = Darwin.fsync(active.fd)
                    dirty = false
                }
                guard let rotated = rotateActiveLocked(current: active.fd) else { return }
                active = rotated
            }
            guard Self.writeAll(fd: active.fd, data: line) else { return }
            active.size += Int64(line.count)
            dirty = true
        }
        if dirty {
            _ = Darwin.fsync(active.fd)
        }
    }

    /// Opens `fileURL` with 0600 permissions, acquires an exclusive `flock`, verifies it is still the active regular
    /// file at `fileURL.path` (retrying if another process rotated it while waiting), and tightens permissions to 0600.
    private func openLockedActiveFile() -> (fd: Int32, size: Int64)? {
        for _ in 0..<8 {
            let fd = Darwin.open(
                fileURL.path,
                O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC,
                Self.filePermissions
            )
            guard fd >= 0 else { return nil }
            if Self.lockFile(fd, LOCK_EX) != 0 {
                Darwin.close(fd)
                return nil
            }
            var fdStat = stat()
            var pathStat = stat()
            guard Darwin.fstat(fd, &fdStat) == 0,
                  (fdStat.st_mode & S_IFMT) == S_IFREG,
                  Darwin.lstat(fileURL.path, &pathStat) == 0,
                  fdStat.st_dev == pathStat.st_dev,
                  fdStat.st_ino == pathStat.st_ino else {
                _ = Self.lockFile(fd, LOCK_UN)
                Darwin.close(fd)
                continue
            }
            if (fdStat.st_mode & 0o777) != Self.filePermissions {
                _ = Darwin.fchmod(fd, Self.filePermissions)
            }
            return (fd, fdStat.st_size)
        }
        return nil
    }

    /// Rotates the locked active file: deletes `.(maxFiles - 1)`, shifts `.k -> .(k + 1)`, moves `superdive.log -> .1`,
    /// and opens + locks a fresh 0600 `superdive.log`. Returns the new `(fd, 0)` on success, leaving `current` closed.
    private func rotateActiveLocked(current fd: Int32) -> (fd: Int32, size: Int64)? {
        if maxFiles <= 1 {
            guard Darwin.ftruncate(fd, 0) == 0 else { return nil }
            _ = Darwin.lseek(fd, 0, SEEK_SET)
            _ = Darwin.fchmod(fd, Self.filePermissions)
            return (fd, 0)
        }

        _ = Darwin.unlink(rotatedURL(maxFiles - 1).path)
        if maxFiles > 2 {
            for index in stride(from: maxFiles - 2, through: 1, by: -1) {
                _ = Darwin.rename(rotatedURL(index).path, rotatedURL(index + 1).path)
            }
        }
        // Keep the active file's permissions at 0600 before moving it to .1.
        _ = Darwin.fchmod(fd, Self.filePermissions)
        guard Darwin.rename(fileURL.path, rotatedURL(1).path) == 0 else {
            return nil
        }

        let newFD = Darwin.open(
            fileURL.path,
            O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC,
            Self.filePermissions
        )
        guard newFD >= 0 else {
            return nil
        }
        _ = Darwin.fchmod(newFD, Self.filePermissions)
        guard Self.lockFile(newFD, LOCK_EX) == 0 else {
            Darwin.close(newFD)
            return nil
        }
        // Release the lock on the rotated .1 file only after locking the new active file.
        _ = Self.lockFile(fd, LOCK_UN)
        Darwin.close(fd)

        var st = stat()
        let size: Int64 = Darwin.fstat(newFD, &st) == 0 ? st.st_size : 0
        return (newFD, size)
    }

    /// Disambiguates BSD `flock(_:_:)` from Darwin's `struct flock`.
    private static func lockFile(_ fd: Int32, _ operation: Int32) -> Int32 {
        let fn: (Int32, Int32) -> Int32 = flock
        return fn(fd, operation)
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < raw.count {
                let result = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if result > 0 {
                    written += result
                } else if result < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}
