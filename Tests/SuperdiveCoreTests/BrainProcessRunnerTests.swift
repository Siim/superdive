import Foundation
import Testing
@testable import SuperdiveCore

/// FoundationProcessRunner against system tools (/bin/cat, /bin/sh, /bin/sleep). No harness CLIs, no network.
@Suite struct BrainProcessRunnerTests {
    static let runner = FoundationProcessRunner(environment: ["PATH": "/usr/bin:/bin"])
    static let tmp = URL(fileURLWithPath: NSTemporaryDirectory())

    static func request(_ executable: String, _ arguments: [String] = [], stdin: String = "",
                        timeout: Duration = .seconds(10), cap: Int = 1 << 20) -> ProcessRequest {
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

    @Test func enforcesTheTimeoutOnTheWholeGroup() async throws {
        // Long enough for a starved runner to start the shell and print before the timeout; the grandchild `sleep 30`
        // would hold a timeout that missed it for 30 s.
        let timeout = Starved.lag
        let started = ContinuousClock.now
        do {
            _ = try await Self.runner.run(Self.request("/bin/sh", ["-c", "printf partial; sleep 30 & wait"], timeout: timeout))
            Issue.record("expected a timeout")
        } catch ProcessFailure.timedOut(let stdout, _) {
            #expect(String(decoding: stdout, as: UTF8.self) == "partial")
        }
        #expect(ContinuousClock.now - started < timeout + Starved.lag)
    }

    @Test func cancellationTerminatesTheProcessGroup() async throws {
        let ready = Self.tmp.appendingPathComponent("superdive-ready-\(UUID().uuidString)")
        let marker = Self.tmp.appendingPathComponent("superdive-cancel-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: ready)
            try? FileManager.default.removeItem(at: marker)
        }
        // The grandchild would create the marker after 2.5 s if the group survived.
        let task = Task {
            try await Self.runner.run(Self.request("/bin/sh", ["-c", "touch '\(ready.path)'; (sleep 2.5; touch '\(marker.path)') & wait"], timeout: .seconds(30)))
        }
        #expect(await Starved.eventually { FileManager.default.fileExists(atPath: ready.path) })
        let started = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - started < .seconds(3) + Starved.lag)
        try await Task.sleep(for: .milliseconds(2800))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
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
        let process = try await Self.runner.start(Self.request("/bin/sleep", ["30"], timeout: .milliseconds(200)))
        let started = ContinuousClock.now
        _ = await process.waitForExit()
        #expect(ContinuousClock.now - started < .milliseconds(200) + Starved.lag * 2, "sleep takes 30 s")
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
