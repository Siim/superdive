import Foundation
import SuperdiveCore
import Testing
@testable import SuperdiveMac

/// Two copies of Superdive open at once: one of them has the schedules, watches and shortcuts (`AppLaterCenterTests` has
/// what the other does then).
@Suite struct SoleCopyTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "superdive-sole-\(UUID().uuidString)")
    private var file: URL { folder.appending(path: "Superdive/open.lock") }

    @Test func theFirstHasThePlaceUntilItIsGone() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var first: SoleCopy? = SoleCopy(fileURL: file)
        #expect(first?.take() == true && first?.take() == true, "asked twice, it still has it")
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        let second = SoleCopy(fileURL: file), isFree = SharedFlag()
        #expect(!second.take())
        second.whenFree { isFree.set() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!isFree.value && !second.take())
        first = nil
        #expect(await Starved.eventually(within: Starved.patience) { isFree.value })
        #expect(second.take() && !SoleCopy(fileURL: file).take())
    }

    /// A crash, a force quit: nothing is left behind that keeps the next one out.
    @Test func aCopyThatIsKilledLetsGo() async throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: file)
        let other = Process(), ready = Pipe(), input = Pipe()
        other.executableURL = URL(filePath: "/bin/zsh")
        other.arguments = ["-fc", "zmodload zsh/system; zsystem flock \"$1\" && print ready; read", "zsh", file.path]
        other.standardOutput = ready
        other.standardInput = input
        try other.run()
        defer { other.terminate() }
        #expect(String(decoding: ready.fileHandleForReading.availableData, as: UTF8.self) == "ready\n")
        let copy = SoleCopy(fileURL: file), isFree = SharedFlag()
        #expect(!copy.take())
        copy.whenFree { isFree.set() }
        kill(other.processIdentifier, SIGKILL)
        #expect(await Starved.eventually(within: Starved.patience) { isFree.value })
    }

    /// The Brain's programs may live a moment longer than the app: started while it had the place, they don't keep it.
    @Test func aProgramItStartedDoesNotKeepThePlace() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var copy: SoleCopy? = SoleCopy(fileURL: file)
        #expect(copy?.take() == true)
        var pid: pid_t = 0
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("600"), nil]
        defer { for argument in arguments { free(argument) } }
        try #require(posix_spawn(&pid, "/bin/sleep", nil, nil, &arguments, nil) == 0)
        defer {
            kill(pid, SIGKILL)
            waitpid(pid, nil, 0)
        }
        copy = nil
        // Not at once: a program another test starts right now has the lock too, for the moment until it runs.
        #expect(await Starved.eventually { SoleCopy(fileURL: file).take() })
    }

    /// Schedules never stop because a lock can't be had.
    @Test func withoutALockItGoesOnAsTheOnlyOne() {
        #expect(SoleCopy(fileURL: URL(filePath: "/dev/null/Superdive/open.lock")).take())
    }

    /// The phone's port is the first copy's: the second doesn't listen beside it, where a phone's words could go to either.
    @Test func aSecondCopyCannotListenOnThePhonesPort() async throws {
        let handlers = RemoteRelayHandlers(status: { RemoteMacStatus() }, command: { _ in .init(accepted: false, reply: "", status: RemoteMacStatus()) },
                                           control: { _ in RemoteMacStatus() }, allowRemoteApproval: { false })
        let first = RemoteRelayServer(tokenStore: .inMemory()), second = RemoteRelayServer(tokenStore: .inMemory())
        let port = try await first.start(port: 0, handlers: handlers)
        await #expect(throws: (any Error).self) { try await second.start(port: port, handlers: handlers) }
        #expect(await !second.isRunning)
        #expect(await first.isRunning)
        await first.stop()
    }

    /// The app can't be built into the tests, so this reads it: schedules and shortcuts start only with the place, whoever
    /// has it later gets them, and the user is told.
    @Test func theAppStartsSchedulesAndShortcutsOnlyWithThePlace() throws {
        let app = try AppSource("Sources/Superdive/AppModel.swift")
        #expect(try #require(app.body(of: "func start()")).contains("if hasPlace { later?.start() } else { waitForPlace() }"))
        #expect(try #require(app.body(of: "private func registerShortcuts()")).contains("guard hasPlace else { return }"))
        #expect(try #require(app.body(of: "private func registerSwitchShortcut")).contains("if wanted, hasPlace {"))
        let wait = try #require(app.body(of: "private func waitForPlace()"))
        #expect(wait.contains("later?.standBy()") && wait.contains("tell(HUDCopy.otherCopy)"))
        let got = try #require(app.body(of: "private func gotPlace()"))
        for part in ["hasPlace = true", "later?.start()", "registerShortcuts()", "syncCodingAgents(enabled: true)", "syncRemoteRelayServer()"] {
            #expect(got.contains(part), "\(part)")
        }
        #expect(try !AppSource("Sources/Superdive/Later/AppModel+Later.swift").text.contains("later.start()"))
    }
}

private final class SharedFlag: @unchecked Sendable {
    // @unchecked: one value behind a lock.
    private let lock = NSLock()
    private var isSet = false
    func set() { lock.withLock { isSet = true } }
    var value: Bool { lock.withLock { isSet } }
}
