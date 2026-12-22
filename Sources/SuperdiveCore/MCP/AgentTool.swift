import Foundation

/// The tools a coding agent gets. Few on purpose: each does one whole job and says honestly how it went. The words here
/// are for a model, which reads nothing else about Superdive.
public enum AgentTool: String, CaseIterable, Sendable {
    case `do`, steps, check, see, status, stop

    /// The first thing a client's model may be told about the server.
    public static let instructions = """
    Superdive uses real Mac apps for you: it looks at a window, clicks, types and checks the result on screen. Best for \
    testing an app you just built. Start the app yourself (`open -g path/to/My.app`), then: `steps` for exact clicks and \
    typing, `check` to test what a window shows, `see` to look at it, and `do` when you know the goal but not the clicks. \
    Superdive works behind the user's windows when the app allows it. A step that sends, deletes, pays or posts waits for \
    the user's own click. The user can stop a task at any moment; if they did, ask them before trying again.
    """

    var title: String {
        switch self {
        case .do: "Do a task in a Mac app"
        case .steps: "Run exact steps in a Mac app"
        case .check: "Check what a Mac app shows"
        case .see: "See a Mac app's window"
        case .status: "What Superdive is doing"
        case .stop: "Stop your task"
        }
    }

    var description: String {
        switch self {
        case .do: """
            Do a task in a Mac app, given in plain words, and wait until it is over. Superdive plans it, clicks, types and \
            looks at the result. Use it when you know the goal but not the exact clicks; `steps` is faster when you know \
            them. The answer has the outcome (done, failed, stopped or busy), the reply, every step that ran, why it \
            stopped, and `verified`: true only when the result was seen on screen. "done" with `verified: false` means \
            nobody saw it work, so `check` it. A step that sends, deletes, pays or posts waits for the user's click, so a \
            call can take minutes.
            """
        case .steps: """
            Run an exact list of clicks, typing, keys, scrolls and waits in one app. Nothing is planned or added: it stops \
            at the first step that fails and says which one and why, and which steps didn't run. Give a step `expect` to \
            have its result checked before the next one, and the list `expect` for a final check. Best for repeatable UI \
            tests.
            """
        case .check: """
            Test what one window shows. Give up to \(AgentCall.maxStatements) plain statements, such as "the Save button \
            is disabled" or "the list has 3 rows". All are judged together on one picture, in about a second, and each \
            comes back true, false or unsure with a probability. Say one visible fact in each. "unsure" is not a pass: \
            reword it or use `see`. The window may be behind others. Nothing is clicked.
            """
        case .see: """
            Get a picture of one app's window, and its controls as text (role, name, whether it is disabled, place in the \
            window). The window may be behind others, but not minimized. Nothing is clicked. To test facts, `check` is \
            cheaper than looking yourself.
            """
        case .status: """
            Whether Superdive is free, who is using it, and anything the user must fix first (a permission, a missing \
            key, a locked Mac). Never waits.
            """
        case .stop: "Stop the task you started, at once. Never stops the user's own task or another agent's."
        }
    }

    private static let app: MCPValue = [
        "type": "string",
        "description": """
        The running app: its name, bundle id, path (the .app, its executable, or the build folder it is in), or \
        "pid:1234". With two copies running, give the path. Start the app first.
        """,
    ]
    private static let window: MCPValue = [
        "type": "string", "description": "Part of the window's title, when the app has several. Its main window otherwise.",
    ]

    private static func statements(_ about: String, atLeast: Int64) -> MCPValue {
        ["type": "array", "items": ["type": "string"], "minItems": .int(atLeast),
         "maxItems": .int(Int64(AgentCall.maxStatements)), "description": .string(about)]
    }

    var inputSchema: MCPValue {
        func schema(_ properties: [String: MCPValue], required: [MCPValue] = []) -> MCPValue {
            ["type": "object", "properties": .object(properties), "required": .array(required), "additionalProperties": false]
        }
        switch self {
        case .do:
            return schema([
                "task": ["type": "string", "description": "What to do, as you would tell a person at the Mac. Include any exact text to type."],
                "app": Self.app,
                "expect": Self.statements("Statements that must be true when it is over, judged as `check` does.", atLeast: 0),
            ], required: ["task"])
        case .steps:
            return schema([
                "app": Self.app,
                "steps": [
                    "type": "array", "minItems": 1, "maxItems": .int(Int64(AgentCall.maxSteps)),
                    "items": [
                        "type": "object", "required": ["action"], "additionalProperties": false,
                        "properties": [
                            "action": ["type": "string", "enum": .array(AgentSteps.Kind.allCases.map { .string($0.rawValue) })],
                            "target": ["type": "string", "description": """
                                What to click, type into or scroll, as it looks on screen: "the Save button in the toolbar". \
                                Needed for clicks. `type` without one types where the cursor is.
                                """],
                            "text": ["type": "string", "description": "For `type`: the exact text."],
                            "keys": ["type": "string", "description": "For `key`: \"return\", \"cmd+s\", \"cmd+shift+z\"."],
                            "direction": ["type": "string", "enum": ["up", "down", "top", "bottom"], "description": "For `scroll`."],
                            "expect": ["type": "string", "description": """
                                What the window shows once the step worked: "the Settings sheet is open". Checked before the \
                                next step. For `wait`: what to wait for.
                                """],
                        ],
                    ],
                ],
                "expect": Self.statements("Statements that must be true after the last step, judged as `check` does.", atLeast: 0),
            ], required: ["app", "steps"])
        case .check:
            return schema([
                "app": Self.app, "window": Self.window,
                "statements": Self.statements("What should be true of the window, one visible fact in each.", atLeast: 1),
                "within": ["type": "integer", "minimum": 0, "maximum": .int(Int64(AgentCall.maxWithin)), "description": """
                    Keep looking for up to this many seconds until every statement is true, for something that loads. \
                    0 (the default) judges what shows now.
                    """],
            ], required: ["app", "statements"])
        case .see:
            return schema(["app": Self.app, "window": Self.window], required: ["app"])
        case .status, .stop:
            return schema([:])
        }
    }

    /// Whether the tool only looks. Clients run such tools side by side and may skip asking the user.
    var onlyLooks: Bool { [.check, .see, .status].contains(self) }

    var definition: MCPValue {
        ["name": .string(rawValue), "title": .string(title), "description": .string(description), "inputSchema": inputSchema,
         "annotations": ["title": .string(title), "readOnlyHint": .bool(onlyLooks), "destructiveHint": .bool(!onlyLooks && self != .stop),
                         "idempotentHint": .bool(onlyLooks || self == .stop), "openWorldHint": .bool(self == .do || self == .steps)]]
    }

    static var definitions: MCPValue { .array(allCases.map(\.definition)) }
}
