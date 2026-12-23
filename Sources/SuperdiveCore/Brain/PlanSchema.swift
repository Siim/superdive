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

    /// A step's fields. Branch steps (`nested`) have no `unless`: contingencies don't nest.
    static func step(nested: Bool) -> [String: Any] {
        var properties: [String: Any] = [
            "kind": ["type": "string", "enum": StepKind.allCases.map(\.rawValue)],
            "target": nullableString(
                "Literal visual description of the one control or field, with its label text, colour and region. "
                + "Required for click (unless targets is set), double_click, right_click and point; for drag, the area the whole path stays "
                + "inside; for type, the field to click first; for draw, the control to anchor (or start of an arrow)."),
            "targets": [
                "type": ["array", "null"], "minItems": 1, "maxItems": Step.maxBatchTargets,
                "items": ["type": "string"],
                "description": "click: ordered list of visual targets on the same unchanged screen to locate in one "
                    + "look and click in sequence (e.g. Calculator keys), or null.",
            ] as [String: Any],
            "text": nullableString(
                "type: the exact final text. say: the answer. point: a short label. "
                + "restyle: style change for Superdive's on-screen text (e.g. \"yellow on black\", \"bigger\", \"reset\"). "
                + "scroll: pages to go, or null. mac: the command, as the instructions list them."),
            "keys": nullableString("key: one chord such as \"cmd+n\" or \"return\"."),
            "app": nullableString("open_app: the app's name."),
            "direction": [
                "type": ["string", "null"],
                "enum": ScrollDirection.allCases.map(\.rawValue as (ScrollDirection) -> Any) + [NSNull()],
            ] as [String: Any],
            "doneWhen": nullableString("A literal condition visible on screen once the step worked, or null."),
            "risky": ["type": "boolean", "description": "True for sending, submitting, deleting, paying or posting."],
            "at": [
                "type": ["array", "null"], "minItems": 2, "maxItems": 4, "items": ["type": "number"],
                "description": "Where target (or a draw anchor) is in the attached screenshot, in its pixels: [x,y] or [left,top,right,bottom].",
            ] as [String: Any],
            "path": [
                "type": ["array", "null"], "minItems": 2, "maxItems": 32,
                "description": "drag or draw(path/arrow): 2 to 32 [x,y] points in the attached screenshot's pixels.",
                "items": ["type": "array", "minItems": 2, "maxItems": 2, "items": ["type": "number"]] as [String: Any],
            ] as [String: Any],
            "shape": [
                "type": ["string", "null"],
                "enum": DrawingShape.allCases.map(\.rawValue as (DrawingShape) -> Any) + [NSNull()],
                "description": "draw: overlay shape (circle, box, arrow, path or text), or null.",
            ] as [String: Any],
            "toTarget": nullableString("draw(arrow): literal visual description of the destination control, or null."),
            "toAt": [
                "type": ["array", "null"], "minItems": 2, "maxItems": 4, "items": ["type": "number"],
                "description": "draw(arrow): where toTarget (or the arrow tip) is in screenshot pixels: [x,y] or [left,top,right,bottom].",
            ] as [String: Any],
            "label": nullableString("draw: short callout caption next to the shape, or the text of a floating text callout."),
            "stepNumber": [
                "type": ["integer", "null"],
                "description": "draw: 1-based step badge number (1, 2, 3...) for numbered teach lessons, or null.",
            ] as [String: Any],
            "timeout": [
                "type": ["number", "null"],
                "description": "draw: optional positive seconds before the drawing fades out on its own, or null to keep it.",
            ] as [String: Any],
            "display": [
                "type": ["integer", "null"],
                "description": "1-based display index from the Displays layout to capture for this step, or null to follow the frontmost window.",
            ] as [String: Any],
        ]
        if !nested {
            properties["unless"] = [
                "type": ["array", "null"],
                "maxItems": StepValidation.maxContingencies,
                "description": "Up to 2 branches for predictable blockers (a save dialog, a cookie banner, a sign-in "
                    + "prompt), or null.",
                "items": contingency,
            ] as [String: Any]
        }
        return [
            "type": "object",
            "additionalProperties": false,
            "required": properties.keys.sorted(),
            "properties": properties,
        ]
    }

    static var contingency: [String: Any] {
        [
            "type": "object",
            "additionalProperties": false,
            "required": ["when", "steps"],
            "properties": [
                "when": ["type": "string", "description": "A literal condition visible on screen while the step is blocked."],
                "steps": [
                    "type": "array", "minItems": 1, "maxItems": StepValidation.maxContingencySteps,
                    "items": step(nested: true),
                ] as [String: Any],
            ] as [String: Any],
        ]
    }

    static var object: [String: Any] {
        [
            "type": "object",
            "additionalProperties": false,
            "required": ["reply", "steps", "more"],
            "properties": [
                "reply": nullableString("Short text shown to the user, or null."),
                "steps": ["type": "array", "maxItems": maxSteps, "items": step(nested: false)] as [String: Any],
                "more": [
                    "type": ["boolean", "null"],
                    "description": "True when a fresh look at the screen is needed after these steps.",
                ] as [String: Any],
            ] as [String: Any],
        ]
    }
}
