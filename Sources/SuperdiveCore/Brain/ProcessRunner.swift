import Foundation
#if os(macOS)
import Synchronization
#endif

/// One child process to run. Arguments go as an array (never through a shell).
public struct ProcessRequest: Sendable, Equatable {
    public var executable: URL
    public var arguments: [String]
    /// The child's whole environment. Brains pass `ProcessRunner.environment()` plus any extra variables.
    public var environment: [String: String]
    public var workingDirectory: URL
    /// Written to stdin, which is then closed (`run`), or written before the caller's own writes (`start`).
    public var stdin: Data
    /// `run`: how long the call may take. `start`: the longest the process may live.
    public var timeout: Duration
    /// Cap for stdout and for stderr, each. Past it a `run` fails and a started process is terminated.
    public var maxOutputBytes: Int
    /// When set, stderr keeps only its latest this-many bytes instead of stopping at `maxOutputBytes`: for a
    /// long-lived process, whose recent stderr is what explains its end.
    public var stderrTailBytes: Int?

    public init(executable: URL, arguments: [String], environment: [String: String] = [:],
                workingDirectory: URL, stdin: Data = Data(), timeout: Duration,
                maxOutputBytes: Int = 16 * 1024 * 1024, stderrTailBytes: Int? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.stdin = stdin
        self.timeout = timeout
        self.maxOutputBytes = maxOutputBytes
        self.stderrTailBytes = stderrTailBytes
    }
}

public struct ProcessResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data

    public init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

public enum ProcessFailure: Error, Sendable, Equatable {
    /// The executable doesn't exist.
    case notFound(String)
    case launchFailed(Int32)
    /// The deadline passed. Carries what the process wrote so far, for error classification only, never for logs.
    case timedOut(stdout: Data, stderr: Data)
    case outputTooLarge
    /// A NUL byte in an argument or environment entry, or a bad environment key.
    case invalidRequest
    /// Writing to a process whose stdin is closed or which has exited.
    case stdinClosed
}

/// A process kept running after `start`: stdout arrives line by line, stdin stays open for later writes.
public protocol RunningProcess: AnyObject, Sendable {
    /// stdout split at LF. Single consumer. Finishes when stdout closes (the process exited or was killed).
    var lines: AsyncStream<String> { get }
    var isRunning: Bool { get }
    /// Writes to stdin. Throws `ProcessFailure.stdinClosed` once stdin is closed or the process is gone.
    func write(_ data: Data) async throws
    func closeStdin()
    /// SIGTERM to the whole process group, then SIGKILL after a grace period.
    func terminate()
    /// What the process wrote to stderr so far (capped, or its tail with `ProcessRequest.stderrTailBytes`).
    func stderr() -> Data
    /// How many bytes the process wrote to stderr so far, including those `stderr()` no longer keeps.
    var stderrCount: Int { get }
    /// Waits for exit and returns the exit code (128 + signal when killed).
    func waitForExit() async -> Int32
}

extension RunningProcess {
    public var stderrCount: Int { stderr().count }
}

/// Runs CLIs. `FoundationProcessRunner` in the app, scripted fakes in tests.
public protocol ProcessRunner: Sendable {
    /// The environment children get: this process's environment with PATH replaced by the login shell's PATH,
    /// resolved once. A menu-bar app launched from Finder otherwise has a bare PATH that misses Homebrew and npm.
    func environment() async -> [String: String]
    /// Runs to completion: writes `stdin`, closes it, collects capped output, enforces the timeout,
    /// and terminates the process group when the calling task is cancelled.
    func run(_ request: ProcessRequest) async throws -> ProcessResult
    /// Starts a long-lived process. `request.stdin` is written first; stdin stays open.
    func start(_ request: ProcessRequest) async throws -> any RunningProcess
}

/// posix_spawn in its own process group, so a timeout or a cancel ends the CLI and everything it started.
public final class FoundationProcessRunner: ProcessRunner {
    /// Process-wide shared runner so login-shell PATH resolution runs once and shared CLI servers (`CodexAppServer`,
    /// `AntigravityACPServer`) stay shared across `Engine` and `Brain` rebuilds.
    public static let shared = FoundationProcessRunner()

    private let inherited: [String: String]
    #if os(macOS)
    private let resolved = Mutex<Task<[String: String], Never>?>(nil)
    #endif

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        inherited = environment
    }

    public func environment() async -> [String: String] {
        #if os(macOS)
        let inherited = inherited
        let task = resolved.withLock { slot -> Task<[String: String], Never> in
            if let slot { return slot }
            let task = Task { await Self.loginShellEnvironment(inherited) }
            slot = task
            return task
        }
        return await task.value
        #else
        return inherited
        #endif
    }

    #if os(macOS)
    /// `/bin/zsh -lc 'printf %s "$PATH"'`, run once. Keeps the inherited PATH when the shell fails.
    static func loginShellEnvironment(_ inherited: [String: String]) async -> [String: String] {
        var environment = inherited
        let request = ProcessRequest(executable: URL(fileURLWithPath: "/bin/zsh"), arguments: ["-lc", "printf %s \"$PATH\""],
                                     environment: inherited, workingDirectory: URL(fileURLWithPath: NSTemporaryDirectory()),
                                     timeout: .seconds(5), maxOutputBytes: 256 * 1024)
        if let result = try? await PosixProcess.runToEnd(request), result.exitCode == 0,
           let path = loginShellPATH(from: result.stdoutText) {
            environment["PATH"] = path
        }
        return environment
    }
    #endif

    /// The PATH printed by a login shell. A noisy `.zprofile` may print lines first, so the last line counts.
    static func loginShellPATH(from output: String) -> String? {
        let line = output.split(whereSeparator: \.isNewline).last.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard line.contains("/"), !line.contains("\0") else { return nil }
        return line
    }

    public func run(_ request: ProcessRequest) async throws -> ProcessResult {
        #if os(macOS)
        try await PosixProcess.runToEnd(request)
        #else
        throw SuperdiveError.brain("Local CLI subprocesses are only available on macOS.")
        #endif
    }

    public func start(_ request: ProcessRequest) async throws -> any RunningProcess {
        #if os(macOS)
        try Task.checkCancellation()
        let process = try PosixProcess(request, keepsRawStdout: false)
        if !request.stdin.isEmpty { try await process.write(request.stdin) }
        return process
        #else
        throw SuperdiveError.brain("Local CLI subprocesses are only available on macOS.")
        #endif
    }
}

#if os(macOS)
// MARK: - posix_spawn process

final class PosixProcess: RunningProcess {
    private struct State {
        var rawStdout = Data()
        var stderr = Data()
        var stderrCount = 0
        var exitCode: Int32?
        var stdinClosed = false
        var timedOut = false
        var overflowed = false
        var terminateRequestedAt: ContinuousClock.Instant?
        var waiters: [CheckedContinuation<Int32, Never>] = []
    }

    let pid: pid_t
    let lines: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    private let stdinFD: Int32
    private let stdoutFD: Int32
    private let stderrFD: Int32
    private let keepsRawStdout: Bool
    private let maxOutputBytes: Int
    private let stderrTailBytes: Int?
    private let deadline: ContinuousClock.Instant
    private let state = Mutex(State())
    private let writes = DispatchQueue(label: "superdive.process.stdin")

    init(_ request: ProcessRequest, keepsRawStdout: Bool) throws {
        let arguments = [request.executable.path] + request.arguments
        let environment = request.environment.map { "\($0.key)=\($0.value)" }
        guard !arguments.contains(where: { $0.contains("\0") }), !environment.contains(where: { $0.contains("\0") }),
              !request.environment.keys.contains(where: { $0.isEmpty || $0.contains("=") }),
              !request.workingDirectory.path.contains("\0"), request.timeout > .zero, request.maxOutputBytes > 0,
              (request.stderrTailBytes ?? 1) > 0 else {
            throw ProcessFailure.invalidRequest
        }
        var fds: [Int32] = []
        func makePipe() throws -> (read: Int32, write: Int32) {
            var ends: [Int32] = [0, 0]
            guard pipe(&ends) == 0 else { throw ProcessFailure.launchFailed(errno) }
            fds += ends
            return (ends[0], ends[1])
        }
        func closeAll() { for fd in fds { close(fd) } }
        let input: (read: Int32, write: Int32), output: (read: Int32, write: Int32), errors: (read: Int32, write: Int32)
        do {
            input = try makePipe()
            output = try makePipe()
            errors = try makePipe()
        } catch {
            closeAll()
            throw error
        }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        var mask = sigset_t()
        sigemptyset(&mask)
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        let setup = [
            posix_spawnattr_setflags(&attributes, Int16(flags)),
            posix_spawnattr_setpgroup(&attributes, 0),
            posix_spawnattr_setsigmask(&attributes, &mask),
            posix_spawnattr_setsigdefault(&attributes, &defaults),
            posix_spawn_file_actions_adddup2(&actions, input.read, STDIN_FILENO),
            posix_spawn_file_actions_adddup2(&actions, output.write, STDOUT_FILENO),
            posix_spawn_file_actions_adddup2(&actions, errors.write, STDERR_FILENO),
            posix_spawn_file_actions_addchdir(&actions, request.workingDirectory.path),
        ]
        guard setup.allSatisfy({ $0 == 0 }),
              fcntl(output.read, F_SETFL, fcntl(output.read, F_GETFL) | O_NONBLOCK) == 0,
              fcntl(errors.read, F_SETFL, fcntl(errors.read, F_GETFL) | O_NONBLOCK) == 0,
              fcntl(input.write, F_SETNOSIGPIPE, 1) == 0 else {
            closeAll()
            throw ProcessFailure.launchFailed(errno)
        }
        let argv = arguments.map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }
        var pid: pid_t = 0
        let spawned = argv.withUnsafeBufferPointer { argvBuffer in
            envp.withUnsafeBufferPointer { envpBuffer in
                posix_spawn(&pid, request.executable.path, &actions, &attributes, argvBuffer.baseAddress!, envpBuffer.baseAddress!)
            }
        }
        guard spawned == 0 else {
            closeAll()
            if spawned == ENOENT { throw ProcessFailure.notFound(request.executable.path) }
            throw ProcessFailure.launchFailed(spawned)
        }
        close(input.read)
        close(output.write)
        close(errors.write)
        self.pid = pid
        stdinFD = input.write
        stdoutFD = output.read
        stderrFD = errors.read
        self.keepsRawStdout = keepsRawStdout
        maxOutputBytes = request.maxOutputBytes
        stderrTailBytes = request.stderrTailBytes
        deadline = .now + request.timeout
        (lines, continuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .unbounded)
        let thread = Thread { [self] in pump() }
        thread.name = "superdive.process.pump"
        thread.start()
    }

    deinit {
        if state.withLock({ $0.exitCode == nil }) { kill(-pid, SIGKILL) }
        if !state.withLock({ $0.stdinClosed }) { close(stdinFD) }
    }

    /// Runs a request to completion with raw stdout.
    static func runToEnd(_ request: ProcessRequest) async throws -> ProcessResult {
        try Task.checkCancellation()
        let process = try PosixProcess(request, keepsRawStdout: true)
        return try await withTaskCancellationHandler {
            if !request.stdin.isEmpty { try? await process.write(request.stdin) }
            process.closeStdin()
            let code = await process.waitForExit()
            try Task.checkCancellation()
            let snapshot = process.state.withLock { $0 }
            if snapshot.overflowed { throw ProcessFailure.outputTooLarge }
            if snapshot.timedOut { throw ProcessFailure.timedOut(stdout: snapshot.rawStdout, stderr: snapshot.stderr) }
            return ProcessResult(exitCode: code, stdout: snapshot.rawStdout, stderr: snapshot.stderr)
        } onCancel: {
            process.terminate()
        }
    }

    var isRunning: Bool { state.withLock { $0.exitCode == nil && $0.terminateRequestedAt == nil } }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            writes.async { [self] in
                guard !state.withLock({ $0.stdinClosed }) else { return continuation.resume(throwing: ProcessFailure.stdinClosed) }
                var offset = 0
                let failed = data.withUnsafeBytes { bytes -> Bool in
                    while offset < bytes.count {
                        let written = Darwin.write(stdinFD, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                        if written > 0 { offset += written } else if written < 0 && errno == EINTR { continue } else { return true }
                    }
                    return false
                }
                if failed { continuation.resume(throwing: ProcessFailure.stdinClosed) } else { continuation.resume() }
            }
        }
    }

    func closeStdin() {
        writes.async { [self] in
            let shouldClose = state.withLock { state -> Bool in
                defer { state.stdinClosed = true }
                return !state.stdinClosed
            }
            if shouldClose { close(stdinFD) }
        }
    }

    func terminate() {
        let first = state.withLock { state -> Bool in
            guard state.exitCode == nil, state.terminateRequestedAt == nil else { return false }
            state.terminateRequestedAt = .now
            return true
        }
        if first { kill(-pid, SIGTERM) }
    }

    func stderr() -> Data { state.withLock { $0.stderr } }

    var stderrCount: Int { state.withLock { $0.stderrCount } }

    func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            let code = state.withLock { state -> Int32? in
                if let code = state.exitCode { return code }
                state.waiters.append(continuation)
                return nil
            }
            if let code { continuation.resume(returning: code) }
        }
    }

    /// The reader loop on its own thread: drains both pipes, splits lines, enforces the deadline and the caps,
    /// escalates SIGTERM to SIGKILL, and reaps.
    private func pump() {
        var stdoutOpen = true
        var stderrOpen = true
        var pending: [UInt8] = []
        var readCursor = 0
        var stdoutCount = 0
        var reapedAt: ContinuousClock.Instant?
        var status: Int32 = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let now = ContinuousClock.now
            if reapedAt == nil {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid || (waited < 0 && errno == ECHILD) { reapedAt = now }
            }
            if reapedAt == nil, now >= deadline, !state.withLock({ $0.timedOut }) {
                state.withLock { $0.timedOut = true }
                terminate()
            }
            if let requested = state.withLock({ $0.terminateRequestedAt }), now - requested >= .seconds(2) {
                kill(-pid, SIGKILL)
            }
            if !stdoutOpen && !stderrOpen && reapedAt != nil { break }
            // Something else in the group may hold the pipes open after the leader exits.
            if let reapedAt, now - reapedAt >= .milliseconds(300) {
                kill(-pid, SIGKILL)
                break
            }
            var polls = [
                pollfd(fd: stdoutOpen ? stdoutFD : -1, events: Int16(POLLIN), revents: 0),
                pollfd(fd: stderrOpen ? stderrFD : -1, events: Int16(POLLIN), revents: 0),
            ]
            _ = poll(&polls, 2, 50)
            for index in 0..<2 where polls[index].fd >= 0 && polls[index].revents != 0 {
                let count = read(polls[index].fd, &buffer, buffer.count)
                if count > 0 {
                    if index == 0 {
                        stdoutCount += count
                        if stdoutCount > maxOutputBytes {
                            state.withLock { $0.overflowed = true }
                            terminate()
                            stdoutOpen = false
                            continue
                        }
                        if keepsRawStdout {
                            state.withLock { $0.rawStdout.append(contentsOf: buffer[0..<count]) }
                        } else {
                            var scan = pending.count
                            pending.append(contentsOf: buffer[0..<count])
                            let total = pending.count
                            while scan < total {
                                if pending[scan] == 10 {
                                    continuation.yield(String(decoding: pending[readCursor..<scan], as: UTF8.self))
                                    readCursor = scan + 1
                                }
                                scan += 1
                            }
                            if readCursor == total {
                                readCursor = 0
                                if pending.capacity > 64 * 1024 {
                                    pending.removeAll(keepingCapacity: false)
                                } else {
                                    pending.removeAll(keepingCapacity: true)
                                }
                            } else if readCursor >= 16 * 1024 && readCursor * 2 >= total {
                                pending.removeSubrange(0..<readCursor)
                                readCursor = 0
                            }
                        }
                    } else {
                        state.withLock { state in
                            state.stderrCount += count
                            if let tail = stderrTailBytes {
                                state.stderr.append(contentsOf: buffer[0..<count])
                                if state.stderr.count > tail { state.stderr = Data(state.stderr.suffix(tail)) }
                            } else {
                                let room = max(0, maxOutputBytes - state.stderr.count)
                                if room > 0 {
                                    state.stderr.append(contentsOf: buffer[0..<min(count, room)])
                                }
                            }
                        }
                    }
                } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    if index == 0 { stdoutOpen = false } else { stderrOpen = false }
                }
            }
        }
        if readCursor < pending.count {
            continuation.yield(String(decoding: pending[readCursor..<pending.count], as: UTF8.self))
        }
        continuation.finish()
        close(stdoutFD)
        close(stderrFD)
        if reapedAt == nil { while waitpid(pid, &status, 0) < 0 && errno == EINTR {} }
        let signal = status & 0x7f
        let code = signal == 0 ? (status >> 8) & 0xff : 128 + signal
        let waiters = state.withLock { state -> [CheckedContinuation<Int32, Never>] in
            state.exitCode = code
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(returning: code) }
        closeStdin()
    }
}
#endif
