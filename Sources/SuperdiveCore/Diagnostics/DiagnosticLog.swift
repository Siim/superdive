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
    private let filePath: String
    private let directoryURL: URL
    private let rotatedPaths: [String]

    private static let maxRetainedPendingCapacity = 512
    private static let maxRetainedWriteBufferBytes = 128 * 1024

    private struct State: Sendable {
        var pending: [Data] = []
        var pendingHead = 0
        var pendingBytes = 0
        var flushTask: Task<Void, Never>?
        var flushToken: UInt64 = 0
        var immediateFlushPending = false

        var pendingCount: Int { pending.count - pendingHead }
    }

    private struct IOState: Sendable {
        var drainBuffer: [Data] = []
        var writeBuffer = Data()
    }

    /// Lock ordering: always acquire `ioState` before `state` (and `record(_:)` only ever acquires `encoder` then
    /// `state`). This guarantees non-blocking appends, deadlock freedom, and strict FIFO disk write ordering.
    private let ioState = Mutex(IOState())
    private let state = Mutex(State())
    private let encoder: Mutex<JSONEncoder>

    public init(url: URL = DiagnosticLog.defaultURL(),
                maxFileBytes: Int = DiagnosticLog.defaultMaxFileBytes,
                maxFiles: Int = DiagnosticLog.defaultMaxFiles,
                flushInterval: Duration = DiagnosticLog.defaultFlushInterval,
                immediateFlushBytes: Int = 64 * 1024,
                maxPendingLines: Int = 4096) {
        let clampedMaxFiles = max(1, maxFiles)
        let path = url.path
        self.fileURL = url
        self.filePath = path
        self.directoryURL = url.deletingLastPathComponent()
        self.maxFileBytes = max(1, maxFileBytes)
        self.maxFiles = clampedMaxFiles
        self.flushInterval = flushInterval > .zero ? flushInterval : .milliseconds(50)
        self.immediateFlushBytes = max(1, immediateFlushBytes)
        self.maxPendingLines = max(1, maxPendingLines)

        let precomputedCount = min(clampedMaxFiles - 1, 64)
        self.rotatedPaths = precomputedCount > 0
            ? (1...precomputedCount).map { path + ".\($0)" }
            : []

        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = Mutex(jsonEncoder)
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
        guard var line = encoder.withLock({ try? $0.encode(record) }) else { return }
        line.append(0x0A) // '\n'

        enum Action {
            case none
            case flushNow
            case scheduleTimer(token: UInt64)
        }

        let action: Action = state.withLock { state in
            if state.pendingCount >= maxPendingLines {
                let oldest = state.pending[state.pendingHead]
                state.pending[state.pendingHead] = Data()
                state.pendingHead += 1
                state.pendingBytes = max(0, state.pendingBytes - oldest.count)
                if state.pendingHead >= maxPendingLines {
                    state.pending.removeFirst(state.pendingHead)
                    state.pendingHead = 0
                }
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
                guard state.flushToken == token, state.pendingCount > 0 else { return true }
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
        ioState.withLock { io in
            let (head, timerToCancel) = state.withLock { state -> (Int, Task<Void, Never>?) in
                swap(&io.drainBuffer, &state.pending)
                let drainedHead = state.pendingHead
                state.pendingHead = 0
                state.pendingBytes = 0
                state.immediateFlushPending = false
                let task = state.flushTask
                state.flushTask = nil
                state.flushToken &+= 1
                return (drainedHead, task)
            }
            timerToCancel?.cancel()
            defer {
                if io.drainBuffer.capacity > Self.maxRetainedPendingCapacity {
                    io.drainBuffer = []
                } else {
                    io.drainBuffer.removeAll(keepingCapacity: true)
                }
            }
            guard head < io.drainBuffer.count else { return }
            writeBatchLocked(io.drainBuffer[head...], writeBuffer: &io.writeBuffer)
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
        URL(fileURLWithPath: rotatedPath(index), isDirectory: false)
    }

    private func rotatedPath(_ index: Int) -> String {
        if index >= 1, index <= rotatedPaths.count {
            return rotatedPaths[index - 1]
        }
        return filePath + ".\(index)"
    }

    // MARK: - POSIX I/O & Rotation

    private enum OpenOutcome {
        case opened(fd: Int32, size: Int64)
        case missingDirectory
        case failed
    }

    private func writeBatchLocked(_ lines: ArraySlice<Data>, writeBuffer: inout Data) {
        var active: (fd: Int32, size: Int64)
        switch openLockedActiveFile() {
        case .opened(let fd, let size):
            active = (fd, size)
        case .missingDirectory:
            try? FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: Self.directoryPermissions]
            )
            guard case .opened(let fd, let size) = openLockedActiveFile() else { return }
            active = (fd, size)
        case .failed:
            return
        }
        defer {
            _ = Self.lockFile(active.fd, LOCK_UN)
            Darwin.close(active.fd)
        }

        let limit = Int64(maxFileBytes)
        var index = lines.startIndex
        let endIndex = lines.endIndex
        while index < endIndex {
            let firstLen = lines[index].count
            let firstSize = Int64(firstLen)
            if active.size > 0, active.size + firstSize > limit {
                guard let rotated = rotateActiveLocked(current: active.fd) else { return }
                active = rotated
            }

            // Coalesce all consecutive lines that fit before the next rotation into one write() syscall.
            let chunkStart = index
            var projectedSize = active.size + firstSize
            var chunkBytes = firstLen
            index += 1
            while index < endIndex {
                let lineLen = lines[index].count
                if projectedSize > 0, projectedSize + Int64(lineLen) > limit {
                    break
                }
                projectedSize += Int64(lineLen)
                chunkBytes += lineLen
                index += 1
            }

            let wrote: Bool
            if index - chunkStart == 1 {
                wrote = Self.writeAll(fd: active.fd, data: lines[chunkStart])
            } else {
                writeBuffer.removeAll(keepingCapacity: true)
                writeBuffer.reserveCapacity(chunkBytes)
                for i in chunkStart..<index {
                    writeBuffer.append(lines[i])
                }
                wrote = Self.writeAll(fd: active.fd, data: writeBuffer)
                if chunkBytes > Self.maxRetainedWriteBufferBytes {
                    writeBuffer = Data()
                }
            }
            guard wrote else { return }
            active.size = projectedSize
            _ = Darwin.fsync(active.fd)
        }
    }

    /// Opens `fileURL` with 0600 permissions, acquires an exclusive `flock`, verifies it is still the active regular
    /// file at `fileURL.path` (retrying if another process rotated it while waiting), and tightens permissions to 0600.
    private func openLockedActiveFile() -> OpenOutcome {
        for _ in 0..<8 {
            let fd = Darwin.open(
                filePath,
                O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC,
                Self.filePermissions
            )
            if fd < 0 {
                return errno == ENOENT ? .missingDirectory : .failed
            }
            if Self.lockFile(fd, LOCK_EX) != 0 {
                Darwin.close(fd)
                return .failed
            }
            var fdStat = stat()
            var pathStat = stat()
            guard Darwin.fstat(fd, &fdStat) == 0,
                  (fdStat.st_mode & S_IFMT) == S_IFREG,
                  Darwin.lstat(filePath, &pathStat) == 0,
                  fdStat.st_dev == pathStat.st_dev,
                  fdStat.st_ino == pathStat.st_ino else {
                _ = Self.lockFile(fd, LOCK_UN)
                Darwin.close(fd)
                continue
            }
            if (fdStat.st_mode & 0o777) != Self.filePermissions {
                _ = Darwin.fchmod(fd, Self.filePermissions)
            }
            return .opened(fd: fd, size: fdStat.st_size)
        }
        return .failed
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

        _ = Darwin.unlink(rotatedPath(maxFiles - 1))
        if maxFiles > 2 {
            for index in stride(from: maxFiles - 2, through: 1, by: -1) {
                _ = Darwin.rename(rotatedPath(index), rotatedPath(index + 1))
            }
        }
        // Keep the active file's permissions at 0600 before moving it to .1.
        _ = Darwin.fchmod(fd, Self.filePermissions)
        guard Darwin.rename(filePath, rotatedPath(1)) == 0 else {
            return nil
        }

        let newFD = Darwin.open(
            filePath,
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
