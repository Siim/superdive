import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct PlanTests {
    @Test func decodesBrainJSONWithNullsAndMissingRisky() throws {
        let json = """
        {"reply": null, "steps": [
          {"kind": "open_app", "app": "Notes", "target": null, "text": null, "keys": null, "direction": null, "doneWhen": "Notes is in front"},
          {"kind": "click", "target": "the New Note button", "doneWhen": "an empty note is open", "risky": false},
          {"kind": "type", "text": "Groceries", "target": null, "doneWhen": null, "risky": false}
        ]}
        """
        let plan = try JSONDecoder().decode(Plan.self, from: Data(json.utf8)).validated(maxSteps: 25)
        #expect(plan.steps.map(\.kind) == [.openApp, .click, .type])
        #expect(plan.steps[0].risky == false)
        #expect(plan.steps[1].target == "the New Note button")
    }

    @Test func rejectsClickWithoutTarget() {
        let plan = Plan(steps: [Step(kind: .click, target: "  ")])
        #expect(throws: PlanError.missingField(step: 0, field: "target")) { try plan.validated(maxSteps: 25) }
    }

    @Test func rejectsTooManySteps() {
        let plan = Plan(steps: Array(repeating: Step(kind: .wait, doneWhen: "x"), count: 26))
        #expect(throws: PlanError.tooManySteps(26)) { try plan.validated(maxSteps: 25) }
    }

    @Test func rejectsUnknownKeys() {
        let plan = Plan(steps: [Step(kind: .key, keys: "cmd+banana")])
        #expect(throws: PlanError.badKeys(step: 0, keys: "cmd+banana")) { try plan.validated(maxSteps: 25) }
    }

    @Test(arguments: [
        ("cmd+n", "cmd+n"), ("Command+Shift+N", "shift+cmd+n"), ("return", "return"), ("enter", "return"),
        ("⌘⇧n", "shift+cmd+n"), ("ctrl alt delete", "ctrl+option+delete"), ("esc", "escape"), ("F5", "f5"),
    ])
    func parsesKeyChords(input: String, expected: String) throws {
        let chord = try #require(KeyChord(parsing: input))
        #expect(chord.description == expected)
    }

    @Test(arguments: ["", "cmd+", "hyper+k", "banana"])
    func rejectsBadChords(input: String) {
        #expect(KeyChord(parsing: input) == nil)
    }

    /// A typed text hides however its letters are encoded: a decomposed "õ" (o + combining tilde) after a task that
    /// typed the composed one, whose phrase `String` holds equal, and in a message that spells it the other way.
    @Test func typedTextHidesInEitherUnicodeEncoding() {
        let composed = "T\u{F5}nis M\u{E4}gi", decomposed = "To\u{303}nis Ma\u{308}gi"
        #expect(Step.redacting([composed], in: "Sent to \(composed).") == "Sent to <10 characters>.")
        let lines = [Step.redacting([decomposed], in: "Sent to \(decomposed)."),
                     Step.redacting([composed], in: "Sent to \(decomposed)."),
                     Step.redacting([decomposed], in: "Sent to \(composed).")]
        #expect(lines.allSatisfy { $0 == "Sent to <10 characters>." }, "\(lines.map { Array($0.unicodeScalars) })")
    }
}
