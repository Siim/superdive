import Foundation
import Testing
@testable import SuperdiveCore

/// The seam every `mac` step goes through; each family's own words and specs are tested in its own file.
@Suite struct MacCommandSeamTests {
    @Test func aMacStepWithoutACommandIsRefused() {
        #expect(throws: PlanError.missingField(step: 0, field: "text")) {
            try Plan(steps: [Step(kind: .mac)]).validated(maxSteps: 5)
        }
        #expect(throws: PlanError.badMacCommand(step: 0, text: "make coffee")) {
            try Plan(steps: [Step(kind: .mac, text: "make coffee")]).validated(maxSteps: 5)
        }
    }

    /// What the calendar and reminders say stays with the task that asked. A new family has to choose (`readsTheUsersOwn`).
    @Test func onlyTheCalendarHoldsTheUsersOwn() throws {
        for spec in ["agenda 2026-12-25", "free 2026-12-25", "next", "reminders"] {
            #expect(try #require(MacCommand(spec: spec), "\(spec)").readsTheUsersOwn, "\(spec)")
        }
        for spec in ["volume 30", "music pause", "arrange back", "open example.com"] {
            #expect(try !#require(MacCommand(spec: spec), "\(spec)").readsTheUsersOwn, "\(spec)")
        }
    }

    /// Words of a coding agent, or of a schedule that runs while nobody looks, never act on "Never ask".
    @Test func onlyThePersonAtTheMacMaySkipReviews() {
        #expect([RequestOrigin.typed, .pushToTalk, .openMic, .cli].allSatisfy { !$0.alwaysAsks })
        #expect(RequestOrigin.agent.alwaysAsks && RequestOrigin.later.alwaysAsks)
        #expect(!RequestOrigin.agent.isTrusted)
        #expect(RequestOrigin.agent.combined(with: .typed) == .agent)
        #expect(RequestOrigin.typed.combined(with: .agent) == .agent)
    }
}
