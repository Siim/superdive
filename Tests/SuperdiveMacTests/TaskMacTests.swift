import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

@Suite struct TaskMacTests {
    private struct Fake: MacControl {
        var fails = false
        func perform(_ command: MacCommand) async throws -> MacOutcome {
            if fails { throw SuperdiveError.refused("no") }
            return MacOutcome(said: "Opened example.com")
        }
    }

    private final class Count: Sendable {
        private let value = Mutex(0)
        var now: Int { value.withLock { $0 } }
        func up() { value.withLock { $0 += 1 } }
    }

    /// The field may have opened while the page was on its way: the keyboard goes back to it, also when the page failed.
    @Test(arguments: [false, true]) func whatCameToTheFrontGivesTheKeyboardBack(fails: Bool) async throws {
        let given = Count()
        let mac = TaskMac(Fake(fails: fails)) { given.up() }
        let page = try #require(MacCommand(spec: "open https://example.com"))
        let done = try? await mac.perform(page)
        #expect((done == nil) == fails)
        #expect(given.now == 1)
    }

    @Test func aTasksCommandsGiveTheKeyboardBackToTheHUD() throws {
        let session = try AppSource("Sources/Superdive/Session/LiveSessionController.swift")
        #expect(session.text.contains("TaskMac(makeMac(nil)) { [weak self] in await self?.giveKeyboardBack() }"))
        let action = try #require(session.body(of: "private func afterAction(_ action: Action) async"))
        #expect(action.contains("giveKeyboardBack()"))
    }
}
