import Foundation

/// Settings > Coding agents. Off until the user turns it on: with it off, the app listens to no agent at all.
public struct CodingAgentSettings: Codable, Equatable, Sendable {
    public var enabled = false

    public init(enabled: Bool = false) { self.enabled = enabled }

    private enum CodingKeys: String, CodingKey { case enabled }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
    }

    /// Where the app keeps its preferences, which `superdive mcp` reads to tell "off" from "not running".
    public static let preferencesKey = "superdive.appPreferences"

    /// How `superdive mcp` starts the app: no window opens over what the user is doing.
    public static let backgroundLaunchArgument = "--background"

    /// The setting out of the app's saved preferences; off when there are none or they can't be read.
    public static func saved(in preferences: Data?) -> CodingAgentSettings {
        struct Saved: Decodable { var codingAgents: CodingAgentSettings? }
        guard let preferences, let saved = try? JSONDecoder().decode(Saved.self, from: preferences) else { return .init() }
        return saved.codingAgents ?? .init()
    }

    /// `~/Library/Application Support/Superdive/agents.sock`: where the running app listens for `superdive mcp`.
    public static var socketURL: URL {
        MemoryStore.defaultURL.deletingLastPathComponent().appendingPathComponent("agents.sock", isDirectory: false)
    }
}

/// What Settings copies for each coding agent, given where Superdive's program is.
public enum CodingAgentSetup: String, CaseIterable, Sendable {
    case claudeCode, codex, json

    /// A tool call may take this long. Codex gives up after 60 seconds unless told otherwise.
    static let toolTimeoutSeconds = 900

    public var title: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .json: "JSON"
        }
    }

    public var help: String {
        switch self {
        case .claudeCode: "Copies a command. Paste it in Terminal."
        case .codex: "Copies a few lines. Add them to ~/.codex/config.toml."
        case .json: "Copies a config for Cursor and other apps that read mcpServers."
        }
    }

    public func text(program: String) -> String {
        switch self {
        case .claudeCode:
            return "claude mcp add --scope user superdive -- \(Self.shellQuoted(program)) mcp"
        case .codex:
            return """
            [mcp_servers.superdive]
            command = \(Self.jsonQuoted(program))
            args = ["mcp"]
            tool_timeout_sec = \(Self.toolTimeoutSeconds)
            """
        case .json:
            return """
            {
              "mcpServers": {
                "superdive": {
                  "command": \(Self.jsonQuoted(program)),
                  "args": ["mcp"]
                }
              }
            }
            """
        }
    }

    /// macOS runs an app opened straight from a download from a random temporary place, gone at the next launch: a
    /// config with that path would stop working.
    public static func isTemporary(program: String) -> Bool { program.contains("/AppTranslocation/") }

    static func shellQuoted(_ text: String) -> String {
        let plain = text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/._-".contains($0)) }
        return plain && !text.isEmpty ? text : "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A TOML basic string and a JSON string quote a path the same way.
    static func jsonQuoted(_ text: String) -> String { String(decoding: MCPValue.string(text).line, as: UTF8.self) }
}
