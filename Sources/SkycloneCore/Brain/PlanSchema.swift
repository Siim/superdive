import Foundation

/// The JSON Schema every harness answers with. Strict-structured-output compatible: every property is
/// required, optional values are nullable instead of absent, and no object allows extra properties.
/// The result decodes with `Plan`'s own Decodable and then goes through `Plan.validated(maxSteps:)`.
public enum PlanSchema {
    public static let maxSteps = 25

    /// The schema as a compact JSON string with sorted keys, for `--json-schema` and `--output-schema`.
    public static let json: String = {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }()

    static func nullableString(_ description: String) -> [String: Any] {
        ["type": ["string", "null"], "description": description]
    }

    static var step: [String: Any] {
        [
            "type": "object",
            "additionalProperties": false,
            "required": ["kind", "target", "text", "keys", "app", "direction", "doneWhen", "risky"],
            "properties": [
                "kind": ["type": "string", "enum": StepKind.allCases.map(\.rawValue)],
                "target": nullableString(
                    "Literal visual description of the one control or field, with its label text, colour and region. "
                    + "Required for click, double_click, right_click and point; for type, the field to click first."),
                "text": nullableString("type: the exact final text. say: the answer. point: a short label."),
                "keys": nullableString("key: one chord such as \"cmd+n\" or \"return\"."),
                "app": nullableString("open_app: the app's name."),
                "direction": [
                    "type": ["string", "null"],
                    "enum": ScrollDirection.allCases.map(\.rawValue as (ScrollDirection) -> Any) + [NSNull()],
                ] as [String: Any],
                "doneWhen": nullableString("A literal condition visible on screen once the step worked, or null."),
                "risky": ["type": "boolean", "description": "True for sending, submitting, deleting, paying or posting."],
            ] as [String: Any],
        ]
    }

    static var object: [String: Any] {
        [
            "type": "object",
            "additionalProperties": false,
            "required": ["reply", "steps"],
            "properties": [
                "reply": nullableString("Short text shown to the user, or null."),
                "steps": ["type": "array", "maxItems": maxSteps, "items": step] as [String: Any],
            ] as [String: Any],
        ]
    }
}
