import Foundation
import Testing
@testable import SuperdiveCore

/// FoundationProcessRunner against system tools (/bin/cat, /bin/sh, /bin/sleep). No harness CLIs, no network.
@Suite struct BrainProcessRunnerTests {
    static let runner = FoundationProcessRunner(environment: ["PATH": "/usr/bin:/bin"])
    static let tmp = URL(fileURLWithPath: NSTemporaryDirectory())

    static func request(_ executable: String, _ arguments: [String] = [], stdin: String = "",
                        timeout: Duration = Starved.never, cap: Int = 1 << 20) -> ProcessRequest {
        ProcessRequest(executable: URL(fileURLWithPath: executable), arguments: arguments, environment: ["PATH": "/usr/bin:/bin"],
                       workingDirectory: tmp, stdin: Data(stdin.utf8), timeout: timeout, maxOutputBytes: cap)
    }

    @Test func runsWithStdinArgumentsAndExitCode() async throws {
        let echoed = try await Self.runner.run(Self.request("/bin/cat", stdin: "hello\nworld"))
        #expect(echoed.exitCode == 0)
        #expect(echoed.stdoutText == "hello\nworld")
        let failing = try await Self.runner.run(Self.request("/bin/sh", ["-c", "printf out; printf err >&2; exit 3"]))
        #expect(failing.exitCode == 3)
        #expect(failing.stdoutText == "out")
        #expect(failing.stderrText == "err")
    }

    @Test func passesTheEnvironmentAndWorkingDirectory() async throws {
        var request = Self.request("/bin/sh", ["-c", "printf '%s|%s' \"$SUPERDIVE_X\" \"$(pwd -P)\""])
        request.environment["SUPERDIVE_X"] = "42"
        let output = try await Self.runner.run(request).stdoutText
        #expect(output.hasPrefix("42|/"))
        #expect(output.hasSuffix(Self.tmp.path))
    }

    @Test func missingExecutableIsNotFound() async {
        await #expect(throws: ProcessFailure.notFound("/nonexistent/claude")) {
            try await Self.runner.run(Self.request("/nonexistent/claude"))
        }
    }

    /// The process number a shell command wrote to `file` with `echo $!`, once it is all there.
    static func grandchild(in file: URL) -> pid_t? {
        guard let said = try? String(contentsOf: file, encoding: .utf8), said.hasSuffix("\n") else { return nil }
        return pid_t(said.dropLast())
    }

    @Test func enforcesTheTimeoutOnTheWholeGroup() async throws {
        let ready = Self.tmp.appendingPathComponent("superdive-ready-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ready) }
        // Long enough for a starved runner to start the shell and print before the timeout; the grandchild `sleep 90`
        // would sleep on after a timeout that missed it.
        let timeout = Starved.lag
        let started = ContinuousClock.now
        do {
            _ = try await Self.runner.run(Self.request("/bin/sh", ["-c", "printf partial; sleep 90 & echo $! > '\(ready.path)'; wait"],
                                                        timeout: timeout))
            Issue.record("expected a timeout")
        } catch ProcessFailure.timedOut(let stdout, _) {
            #expect(String(decoding: stdout, as: UTF8.self) == "partial")
        }
        let pid = try #require(Self.grandchild(in: ready))
        #expect(await Starved.eventually { kill(pid, 0) != 0 }, "the grandchild is gone too")
        #expect(ContinuousClock.now - started < Starved.hang)
    }

    @Test func cancellationTerminatesTheProcessGroup() async throws {
        let ready = Self.tmp.appendingPathComponent("superdive-ready-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ready) }
        // The grandchild says its process number. It would sleep on for 90 s if the group survived.
        let task = Task {
            try await Self.runner.run(Self.request("/bin/sh", ["-c", "sleep 90 & echo $! > '\(ready.path)'; wait"], timeout: Starved.never))
        }
        #expect(await Starved.eventually { Self.grandchild(in: ready) != nil })
        let pid = try #require(Self.grandchild(in: ready))
        #expect(kill(pid, 0) == 0, "it runs")
        let started = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await Starved.eventually { kill(pid, 0) != 0 }, "the grandchild is gone too")
        #expect(ContinuousClock.now - started < Starved.hang)
    }

    @Test func capsOutput() async {
        await #expect(throws: ProcessFailure.outputTooLarge) {
            try await Self.runner.run(Self.request("/bin/sh", ["-c", "head -c 100000 /dev/zero"], cap: 1000))
        }
    }

    @Test func longLivedProcessStreamsLinesAndTakesWrites() async throws {
        let process = try await Self.runner.start(Self.request("/bin/cat", stdin: "first\n", timeout: .seconds(30)))
        var iterator = process.lines.makeAsyncIterator()
        #expect(await iterator.next() == "first")
        try await process.write(Data("second\nthird".utf8))
        #expect(await iterator.next() == "second")
        #expect(process.isRunning)
        process.closeStdin()
        #expect(await iterator.next() == "third") // the unterminated tail
        #expect(await iterator.next() == nil)
        #expect(await process.waitForExit() == 0)
        await #expect(throws: ProcessFailure.stdinClosed) { try await process.write(Data("late".utf8)) }
    }

    @Test func terminateEndsALongLivedProcess() async throws {
        let process = try await Self.runner.start(Self.request("/bin/sh", ["-c", "echo ready; echo oops >&2; sleep 30"], timeout: .seconds(30)))
        var iterator = process.lines.makeAsyncIterator()
        #expect(await iterator.next() == "ready")
        process.terminate()
        #expect(!process.isRunning)
        #expect(await process.waitForExit() == 128 + SIGTERM)
        #expect(await iterator.next() == nil)
        #expect(String(decoding: process.stderr(), as: UTF8.self) == "oops\n")
    }

    /// A long-lived process can keep only its latest stderr, however much it writes, and still counts all of it.
    @Test func aLongLivedProcessCanKeepOnlyTheTailOfItsStderr() async throws {
        var request = Self.request("/bin/sh", ["-c", "printf aaaaaaaaaa >&2; printf bbbbbbbbbb >&2; echo ready; sleep 30"],
                                   timeout: .seconds(30))
        request.stderrTailBytes = 8
        let process = try await Self.runner.start(request)
        var iterator = process.lines.makeAsyncIterator()
        #expect(await iterator.next() == "ready")
        #expect(await brainEventually { process.stderrCount == 20 })
        #expect(String(decoding: process.stderr(), as: UTF8.self) == "bbbbbbbb")
        process.terminate()
        _ = await process.waitForExit()
    }

    @Test func longLivedProcessDiesAtItsLifetime() async throws {
        let process = try await Self.runner.start(Self.request("/bin/sleep", ["90"], timeout: .milliseconds(200)))
        let started = ContinuousClock.now
        _ = await process.waitForExit()
        #expect(ContinuousClock.now - started < Starved.hang, "sleep takes 90 s")
    }

    @Test(arguments: [
        ("/opt/homebrew/bin:/usr/bin:/bin", "/opt/homebrew/bin:/usr/bin:/bin"),
        ("Welcome to zsh!\n/usr/local/bin:/usr/bin", "/usr/local/bin:/usr/bin"),
        ("", nil),
        ("no path here", nil),
    ])
    func parsesTheLoginShellPATH(output: String, expected: String?) {
        #expect(FoundationProcessRunner.loginShellPATH(from: output) == expected)
    }

    @Test func rejectsNULBytes() async {
        await #expect(throws: ProcessFailure.invalidRequest) { try await Self.runner.run(Self.request("/bin/echo", ["a\0b"])) }
    }
}
