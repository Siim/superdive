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

    @Test func dragWithPathDecodesValidatesAndRoundTrips() throws {
        let json = #"{"kind":"drag","target":"the white canvas","path":[[0.2,0.3],[0.6,0.7]],"at":null}"#
        let decoded = try JSONDecoder().decode(Step.self, from: Data(json.utf8))
        let step = try #require(try Plan(steps: [decoded]).validated(maxSteps: 25).steps.first)
        #expect(step == Step(kind: .drag, target: "the white canvas", path: [[0.2, 0.3], [0.6, 0.7]]))
        #expect(step.summary == "Drag in the white canvas (2 points)")
        #expect(try JSONDecoder().decode(Step.self, from: JSONEncoder().encode(step)) == step)
        // A step without them writes neither key.
        let click = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Step(kind: .click, target: "OK"))) as? [String: Any]
        #expect(click?["at"] == nil)
        #expect(click?["path"] == nil)
        #expect(click?["kind"] as? String == "click")
    }

    @Test func dragNeedsATargetAndAWellFormedPath() throws {
        func validated(_ step: Step) throws -> Step { try Plan(steps: [step]).validated(maxSteps: 25).steps[0] }
        #expect(throws: PlanError.missingField(step: 0, field: "target")) {
            try validated(Step(kind: .drag, path: [[0, 0], [1, 1]]))
        }
        #expect(throws: PlanError.missingField(step: 0, field: "path")) { try validated(Step(kind: .drag, target: "the canvas")) }
        let bad: [[[Double]]] = [
            [[0.5, 0.5]], // one point
            Array(repeating: [0.5, 0.5], count: 33),
            [[0.1, 0.2, 0.3], [0.5, 0.5]], // a point with three numbers
            [[.nan, 0.5], [0.5, 0.5]],
            [[0.5, 0.5], [1.2, 0.5]], // off the screenshot
        ]
        for path in bad {
            #expect(throws: PlanError.badCoordinates(step: 0, field: "path"), "\(path)") {
                try validated(Step(kind: .drag, target: "the canvas", path: path))
            }
        }
        // 32 points fit, and a point a pixel past the edge is clamped onto it.
        let edge = try validated(Step(kind: .drag, target: "the canvas",
                                      path: Array(repeating: [0.5, 0.5], count: 31) + [[1.005, -0.005]]))
        #expect(edge.path?.count == 32)
        #expect(edge.path?.last == [1, 0])
    }

    @Test func atIsCheckedAndDroppedWhereNothingIsGrounded() throws {
        func validated(_ steps: [Step]) throws -> [Step] { try Plan(steps: steps).validated(maxSteps: 25).steps }
        #expect(try validated([Step(kind: .click, target: "the Pen tool", at: [0.5, 0.5])])[0].at == [0.5, 0.5])
        // Three numbers, boxes whose right is left of their left or whose bottom is above their top, and values off the
        // screenshot: dropped, as the target is still grounded without them.
        for at in [[0.1, 0.2, 0.3], [0.6, 0.2, 0.4, 0.3], [0.2, 0.6, 0.4, 0.3], [1.5, 0.5]] {
            #expect(try validated([Step(kind: .click, target: "the Pen tool", at: at)])[0].at == nil, "\(at)")
        }
        let steps = try validated([
            Step(kind: .key, keys: "r", at: [0.5, 0.5]),
            Step(kind: .click, target: "the canvas", path: [[0, 0], [1, 1]]),
            Step(kind: .type, text: "hi", at: [0.5, 0.5]), // typing at the focus finds nothing
            Step(kind: .type, target: "the To field", text: "hi", at: [0.2, 0.1, 0.4, 0.15]),
        ])
        #expect(steps.map(\.at) == [nil, nil, nil, [0.2, 0.1, 0.4, 0.15]])
        #expect(steps[1].path == nil)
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

    @Test func drawStepDecodesValidatesAndRoundTripsAllShapes() throws {
        let json = #"""
        {"reply":"Showing you","steps":[
          {"kind":"draw","shape":"circle","target":"the File menu","label":"Start here","stepNumber":1,"timeout":15},
          {"kind":"draw","shape":"box","at":[0.1,0.2,0.4,0.5],"label":"Toolbar"},
          {"kind":"draw","shape":"arrow","target":"the File menu","toTarget":"the Save button","label":"Save here"},
          {"kind":"draw","shape":"arrow","at":[0.1,0.1],"toAt":[0.8,0.6]},
          {"kind":"draw","shape":"path","path":[[0.1,0.2],[0.3,0.4],[0.5,0.25]]},
          {"kind":"draw","shape":"text","at":[0.5,0.5],"label":"Check this box"},
          {"kind":"clear_drawings"}
        ]}
        """#
        let plan = try JSONDecoder().decode(Plan.self, from: Data(json.utf8)).validated(maxSteps: 25)
        #expect(plan.steps.count == 7)
        #expect(plan.steps[0] == Step(kind: .draw, target: "the File menu", shape: .circle, label: "Start here",
                                      stepNumber: 1, timeout: 15))
        #expect(plan.steps[1] == Step(kind: .draw, at: [0.1, 0.2, 0.4, 0.5], shape: .box, label: "Toolbar"))
        #expect(plan.steps[2] == Step(kind: .draw, target: "the File menu", shape: .arrow,
                                      toTarget: "the Save button", label: "Save here"))
        #expect(plan.steps[3] == Step(kind: .draw, at: [0.1, 0.1], shape: .arrow, toAt: [0.8, 0.6]))
        #expect(plan.steps[4] == Step(kind: .draw, path: [[0.1, 0.2], [0.3, 0.4], [0.5, 0.25]], shape: .path))
        #expect(plan.steps[5] == Step(kind: .draw, at: [0.5, 0.5], shape: .text, label: "Check this box"))
        #expect(plan.steps[6] == Step(kind: .clearDrawings))
        #expect(plan.steps[6].summary == "Clear drawings")

        // Round-trips cleanly without polluting non-draw steps with draw keys.
        let encoded = try JSONEncoder().encode(plan)
        #expect(try JSONDecoder().decode(Plan.self, from: encoded) == plan)
        let click = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Step(kind: .click, target: "OK"))) as? [String: Any]
        for key in ["shape", "toTarget", "toAt", "label", "stepNumber", "timeout"] {
            #expect(click?[key] == nil, "\(key)")
        }
    }

    @Test func drawStepValidationRejectsMissingFieldsAndBadCoordinates() throws {
        func validated(_ step: Step) throws -> Step { try Plan(steps: [step]).validated(maxSteps: 25).steps[0] }
        #expect(throws: PlanError.missingField(step: 0, field: "shape")) { try validated(Step(kind: .draw, target: "Save")) }
        #expect(throws: PlanError.missingField(step: 0, field: "target")) { try validated(Step(kind: .draw, shape: .circle)) }
        #expect(throws: PlanError.missingField(step: 0, field: "target")) { try validated(Step(kind: .draw, shape: .box)) }
        #expect(throws: PlanError.missingField(step: 0, field: "target")) {
            try validated(Step(kind: .draw, shape: .arrow, toTarget: "Save"))
        }
        #expect(throws: PlanError.missingField(step: 0, field: "toTarget")) {
            try validated(Step(kind: .draw, target: "File", shape: .arrow))
        }
        #expect(throws: PlanError.missingField(step: 0, field: "path")) { try validated(Step(kind: .draw, shape: .path)) }
        #expect(throws: PlanError.badCoordinates(step: 0, field: "path")) {
            try validated(Step(kind: .draw, path: [[0.5, 0.5]], shape: .path))
        }
        #expect(throws: PlanError.missingField(step: 0, field: "label")) {
            try validated(Step(kind: .draw, at: [0.5, 0.5], shape: .text))
        }
        #expect(throws: PlanError.missingField(step: 0, field: "target")) {
            try validated(Step(kind: .draw, shape: .text, label: "Hello"))
        }
        #expect(throws: PlanError.badCoordinates(step: 0, field: "at")) {
            try validated(Step(kind: .draw, at: [2.0, 0.5], shape: .circle))
        }
        #expect(throws: PlanError.badCoordinates(step: 0, field: "toAt")) {
            try validated(Step(kind: .draw, at: [0.2, 0.2], shape: .arrow, toAt: [0.8, 0.5, 0.3, 0.9]))
        }

        // Non-positive stepNumber or timeout is dropped cleanly.
        let cleaned = try validated(Step(kind: .draw, target: "Save", shape: .circle, stepNumber: 0, timeout: -5))
        #expect(cleaned.stepNumber == nil && cleaned.timeout == nil)
    }

    @Test func drawRedactedSummaryHidesLabelsAndTypedWords() {
        let step = Step(kind: .draw, target: "the row reading 4921", shape: .arrow, toTarget: "the 4921 Save button",
                        label: "Start here 4921", stepNumber: 1)
        let redacted = step.redactedSummary(typed: ["4921"])
        #expect(!redacted.contains("Start here"))
        #expect(!redacted.contains("4921"))
        #expect(redacted.contains("<15 characters>"))
        #expect(redacted.contains("<4 characters>"))
    }

    @Test func multiTargetClickDecodesValidatesRedactsAndRoundTrips() throws {
        let json = """
        {"reply": null, "steps": [
          {"kind": "click", "target": null, "targets": ["  the 1 key ", "the 2 key", " ", "the = key"], "text": null, "keys": null, "app": null, "direction": null, "doneWhen": "the display shows 12", "risky": false}
        ]}
        """
        let plan = try JSONDecoder().decode(Plan.self, from: Data(json.utf8)).validated(maxSteps: 25)
        let step = try #require(plan.steps.first)
        #expect(step.targets == ["the 1 key", "the 2 key", "the = key"])
        #expect(step.target == nil)
        #expect(step.summary == "Click the 1 key → the 2 key → the = key")
        #expect(try JSONDecoder().decode(Step.self, from: JSONEncoder().encode(step)) == step)

        // A single-target click omits "targets" when encoded.
        let single = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Step(kind: .click, target: "OK"))) as? [String: Any]
        #expect(single?["targets"] == nil)

        // Empty/whitespace targets with no target still fail missingField("target").
        #expect(throws: PlanError.missingField(step: 0, field: "target")) {
            try Plan(steps: [Step(kind: .click, targets: [" ", ""])]).validated(maxSteps: 25)
        }

        // Too many targets (> maxBatchTargets) fails cleanly.
        let tooMany = Array(repeating: "the 1 key", count: Step.maxBatchTargets + 1)
        #expect(throws: PlanError.tooManyTargets(step: 0, count: Step.maxBatchTargets + 1)) {
            try Plan(steps: [Step(kind: .click, targets: tooMany)]).validated(maxSteps: 25)
        }

        // Non-click steps drop `targets`; `at` is dropped when `targets` is set on a click.
        let cleaned = try Plan(steps: [
            Step(kind: .key, keys: "return", targets: ["a", "b"]),
            Step(kind: .click, at: [0.5, 0.5], targets: ["the 1 key", "the 2 key"]),
        ]).validated(maxSteps: 25).steps
        #expect(cleaned[0].targets == nil)
        #expect(cleaned[1].at == nil)
        #expect(cleaned[1].targets == ["the 1 key", "the 2 key"])

        // Typed secrets quoted inside `targets` are redacted in `redactedSummary(typed:)`.
        let quoted = Step(kind: .click, targets: ["the secret4921 tab", "the OK button"])
        #expect(quoted.redactedSummary(typed: ["secret4921"]) == "Click the <10 characters> tab → the OK button")
    }
}
