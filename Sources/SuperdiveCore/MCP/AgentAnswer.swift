import Foundation

/// What a tool call answers: words for the model, the same facts as fields, and a picture for `see`.
public struct AgentAnswer: Sendable, Equatable {
    public var text: String
    /// The same facts as JSON. Left out next to a picture: some clients show the model only these fields when there are
    /// any, and the picture would be lost.
    public var fields: MCPValue?
    /// A JPEG. It goes to the agent only here, and nowhere on disk.
    public var picture: Data?
    /// The tool didn't do what was asked. The model reads `text` and can put it right.
    public var isError: Bool

    public init(_ text: String, fields: MCPValue? = nil, picture: Data? = nil, isError: Bool = false) {
        self.text = text
        self.fields = fields
        self.picture = picture
        self.isError = isError
    }

    static func problem(_ message: String, outcome: String = "failed") -> AgentAnswer {
        AgentAnswer(message, fields: ["outcome": .string(outcome), "reason": .string(message)], isError: true)
    }

    /// The feature is off in Settings.
    public static let off = problem("""
        Superdive isn't open to coding agents yet. Ask the user to turn it on: click Superdive in the menu bar, then \
        Settings > Coding agents > "Let coding agents use Superdive". Then try again; nothing needs restarting.
        """, outcome: "off")

    /// The fields of an MCP tool result.
    var result: [String: MCPValue] {
        var content: [MCPValue] = []
        if let picture {
            content.append(["type": "image", "mimeType": "image/jpeg", "data": .string(picture.base64EncodedString())])
        }
        content.append(["type": "text", "text": .string(text)])
        var result: [String: MCPValue] = ["content": .array(content), "isError": .bool(isError)]
        if let fields { result["structuredContent"] = fields }
        return result
    }

    // MARK: Between the app and `superdive mcp`

    var value: MCPValue {
        var value: [String: MCPValue] = ["text": .string(text), "isError": .bool(isError)]
        if let fields { value["fields"] = fields }
        if let picture { value["picture"] = .string(picture.base64EncodedString()) }
        return .object(value)
    }

    init?(_ value: MCPValue?) {
        guard let value, let text = value["text"]?.string else { return nil }
        self.init(text, fields: value["fields"], picture: value["picture"]?.string.flatMap { Data(base64Encoded: $0) },
                  isError: value["isError"]?.bool ?? false)
    }
}
