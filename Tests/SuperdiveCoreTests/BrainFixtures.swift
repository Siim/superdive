import Foundation
@testable import SuperdiveCore

/// Harness output samples. The "captured" ones were recorded once from the real CLIs (claude 2.1.347,
/// codex-cli 0.164.0, Antigravity language server 2.39.0) planning "open Calculator and compute 12 times 7",
/// then scrubbed: ids and UUIDs zeroed, home paths replaced, long environment listings and echoed prompts trimmed.
/// The "shaped" ones follow the same envelopes for error cases that can't be triggered on demand.
enum BrainFixtures {
    // MARK: Captured

    static let claudeStream = #"""
    {"type":"system","subtype":"ui_invalidate","event":"ui.render","uuid":"00000000-0000-0000-0000-000000000000","session_id":"00000000-0000-0000-0000-000000000000","written_at":"2026-12-15T00:53:28.593Z"}
    {"type":"system","subtype":"init","cwd":"/tmp/superdive","session_id":"00000000-0000-0000-0000-000000000000","tools":["StructuredOutput"],"model":"claude-sonnet-5-5","permissionMode":"default","apiKeySource":"none","claude_code_version":"2.1.347","capabilities":["interrupt_receipt_v1","interrupt_cancel_queued_v1","interrupt_send_now_v1","interrupt_requeue_taken_v1","msg_SCRUBBED_v1","request_marker_lists_v1","ask_user_question_unanswered_v1","lifecycle_wakeup_source_v1","sdk_mcp_tools_list_changed","sdk_mcp_manifests","mcp_read_resource_v1","mcp_tool_ui_meta_v1","ui_surface_v1","mcp_call_result_not_for_model_v1","mcp_call_soft_error_result_v1","mcp_call_check_permissions_v1","voice_call_talk_line_v1","withdrawn_files_note_v2","withdrawn_tools_v1","file_attachments_keep_existing_v1","ui_pane_widget_v1","reload_plugins_refuse_if_busy_v1","get_usage_detached_v1","rewind_replaces_restart_v1","draft_activity_no_model_request_v1","lifecycle_idle_v1","comment_images_v1"],"analytics_disabled":false,"product_feedback_disabled":false,"served_by_anthropic":false,"uuid":"00000000-0000-0000-0000-000000000000","sandbox_enabled":false,"original_cwd":"/tmp/superdive","additional_directories":[],"messaging_socket_path":"/tmp/cc-socks/902.sock","fast_mode_state":"off","fast_mode_disabled_reason":"sdk_opt_in_required","per_turn_effort_active":true,"ultrathink_available":false,"ultrathink_typed_raises":false,"view_mode":"default","written_at":"2026-12-15T00:53:28.608Z"}
    {"type":"assistant","message":{"model":"claude-sonnet-5-5","id":"msg_SCRUBBED","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_SCRUBBED","name":"StructuredOutput","input":{"reply":"Opening Calculator and computing 12 × 7 (84).","steps":[{"kind":"open_app","target":null,"text":null,"keys":null,"app":"Calculator","direction":null,"doneWhen":"a Calculator window is in front","risky":false},{"kind":"type","target":null,"text":"12*7","keys":null,"app":null,"direction":null,"doneWhen":null,"risky":false},{"kind":"key","target":null,"text":null,"keys":"return","app":null,"direction":null,"doneWhen":"the Calculator display shows 84","risky":false}]},"caller":{"type":"direct"}}],"container":null,"stop_reason":null,"stop_sequence":null,"stop_details":null,"usage":{"input_tokens":2,"cache_creation_input_tokens":3199,"cache_read_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":3199},"output_tokens":40,"service_tier":"standard","inference_geo":"global","speed":"standard"},"input_transformations":[],"diagnostics":null,"context_management":null},"parent_tool_use_id":null,"session_id":"00000000-0000-0000-0000-000000000000","uuid":"00000000-0000-0000-0000-000000000000","timestamp":"2026-12-15T00:53:30.508Z","wire_tool_inputs":{"toolu_SCRUBBED":{"reply":"Opening Calculator and computing 12 × 7 (84).","steps":[{"kind":"open_app","target":null,"text":null,"keys":null,"app":"Calculator","direction":null,"doneWhen":"a Calculator window is in front","risky":false},{"kind":"type","target":null,"text":"12*7","keys":null,"app":null,"direction":null,"doneWhen":null,"risky":false},{"kind":"key","target":null,"text":null,"keys":"return","app":null,"direction":null,"doneWhen":"the Calculator display shows 84","risky":false}]}}}
    {"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_SCRUBBED","type":"tool_result","content":"Structured output provided successfully"}]},"parent_tool_use_id":null,"session_id":"00000000-0000-0000-0000-000000000000","uuid":"00000000-0000-0000-0000-000000000000","timestamp":"2026-12-15T00:53:30.511Z","tool_use_result":"Structured output provided successfully","tool_result_meta":[{"id":"toolu_SCRUBBED","permission_decision":{"decision":"accept","source":"config"}}]}
    {"duration_api_ms":2962,"stop_reason":"tool_use","session_id":"00000000-0000-0000-0000-000000000000","total_cost_usd":0.019314,"usage":{"input_tokens":2,"cache_creation_input_tokens":3199,"cache_read_input_tokens":0,"output_tokens":281,"output_tokens_details":{"thinking_tokens":0},"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"service_tier":"standard","cache_creation":{"ephemeral_1h_input_tokens":3199,"ephemeral_5m_input_tokens":0},"inference_geo":"global","iterations":[{"input_tokens":2,"output_tokens":281,"cache_read_input_tokens":0,"cache_creation_input_tokens":3199,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":3199},"type":"message"}],"speed":"standard","fallback_credit":null},"permission_denials":[],"terminal_reason":"completed","fast_mode_state":"off","fast_mode_disabled_reason":"sdk_opt_in_required","safety_stops":0,"is_error":false,"num_turns":2,"subtype":"success","api_error_status":null,"result":"{\"reply\":\"Opening Calculator and computing 12 × 7 (84).\",\"steps\":[{\"kind\":\"open_app\",\"target\":null,\"text\":null,\"keys\":null,\"app\":\"Calculator\",\"direction\":null,\"doneWhen\":\"a Calculator window is in front\",\"risky\":false},{\"kind\":\"type\",\"target\":null,\"text\":\"12*7\",\"keys\":null,\"app\":null,\"direction\":null,\"doneWhen\":null,\"risky\":false},{\"kind\":\"key\",\"target\":null,\"text\":null,\"keys\":\"return\",\"app\":null,\"direction\":null,\"doneWhen\":\"the Calculator display shows 84\",\"risky\":false}]}","structured_output":{"reply":"Opening Calculator and computing 12 × 7 (84).","steps":[{"kind":"open_app","target":null,"text":null,"keys":null,"app":"Calculator","direction":null,"doneWhen":"a Calculator window is in front","risky":false},{"kind":"type","target":null,"text":"12*7","keys":null,"app":null,"direction":null,"doneWhen":null,"risky":false},{"kind":"key","target":null,"text":null,"keys":"return","app":null,"direction":null,"doneWhen":"the Calculator display shows 84","risky":false}]},"ttft_ms":1908,"type":"result","duration_ms":1913,"uuid":"00000000-0000-0000-0000-000000000000","ttft_stream_ms":779,"time_to_request_ms":13,"first_content_frame_ms":780,"queued_turn_count":0,"result_index":0,"written_at":"2026-12-15T00:53:30.513Z"}
    """#

    static let claudeAuthStatus = #"""
    {
      "loggedIn": true,
      "authMethod": "oauth_token",
      "apiProvider": "firstParty",
      "analyticsDisabled": false,
      "projectsDirectory": "/Users/user/.claude/projects",
      "configDirectory": "/Users/user/.claude",
      "loginExpiresAt": null,
      "consoleProfileSignInOffered": true
    }
    """#

    static let codexSuccessStdout = #"""
    {"type":"thread.started","thread_id":"00000000-0000-0000-0000-000000000000"}
    {"type":"turn.started"}
    {"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"{\"reply\":null,\"steps\":[{\"app\":\"Calculator\",\"direction\":null,\"doneWhen\":\"a Calculator window is in front\",\"keys\":null,\"kind\":\"open_app\",\"risky\":false,\"target\":null,\"text\":null},{\"app\":null,\"direction\":null,\"doneWhen\":null,\"keys\":null,\"kind\":\"type\",\"risky\":false,\"target\":null,\"text\":\"12*7\"},{\"app\":null,\"direction\":null,\"doneWhen\":\"the Calculator display shows 84\",\"keys\":null,\"kind\":\"wait\",\"risky\":false,\"target\":null,\"text\":null}]}"}}
    {"type":"turn.completed","usage":{"input_tokens":17849,"cached_input_tokens":0,"cache_write_input_tokens":0,"output_tokens":134,"reasoning_output_tokens":0}}
    """#

    static let codexSuccessLastMessage = #"""
    {"reply":null,"steps":[{"app":"Calculator","direction":null,"doneWhen":"a Calculator window is in front","keys":null,"kind":"open_app","risky":false,"target":null,"text":null},{"app":null,"direction":null,"doneWhen":null,"keys":null,"kind":"type","risky":false,"target":null,"text":"12*7"},{"app":null,"direction":null,"doneWhen":"the Calculator display shows 84","keys":null,"kind":"wait","risky":false,"target":null,"text":null}]}
    """#

    static let codexModelNotFoundStdout = #"""
    {"type":"thread.started","thread_id":"00000000-0000-0000-0000-000000000000"}
    {"type":"item.completed","item":{"id":"item_0","type":"error","message":"Model metadata for `gpt-6.2-sol` not found. Defaulting to fallback metadata; this can degrade performance and cause issues."}}
    {"type":"turn.started"}
    {"type":"error","message":"{\"type\":\"error\",\"status\":400,\"error\":{\"type\":\"invalid_request_error\",\"message\":\"The 'gpt-6.2-sol' model is not supported when using Codex with a ChatGPT account.\",\"code\":\"model_not_found\",\"subreason\":\"model_not_in_accessible_catalog\"}}"}
    {"type":"turn.failed","error":{"message":"{\"type\":\"error\",\"status\":400,\"error\":{\"type\":\"invalid_request_error\",\"message\":\"The 'gpt-6.2-sol' model is not supported when using Codex with a ChatGPT account.\",\"code\":\"model_not_found\",\"subreason\":\"model_not_in_accessible_catalog\"}}"}}
    """#

    static let antigravityNewConversation = #"""
    {
      "response": {
        "newConversation": {
          "prompt": "You are the Brain of Superdive… (prompt echoed back, trimmed)",
          "conversationId": "00000000-0000-0000-0000-000000000000"
        }
      }
    }
    """#

    static let antigravityTranscript = #"""
    {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-15T00:53:47Z","content":"<USER_REQUEST>\n…system prompt and task…\n</USER_REQUEST>","truncated_fields":["content"]}
    {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-15T00:53:47Z","model":"gemini-4-hydrogen-tiered-high","input_tokens":3603,"cache_read_tokens":16517,"output_tokens":2080,"content":"{\"reply\":null,\"steps\":[{\"kind\":\"open_app\",\"target\":null,\"text\":null,\"keys\":null,\"app\":\"Calculator\",\"direction\":null,\"doneWhen\":\"a Calculator window is in front\",\"risky\":false},{\"kind\":\"type\",\"target\":null,\"text\":\"12*7\",\"keys\":null,\"app\":null,\"direction\":null,\"doneWhen\":null,\"risky\":false},{\"kind\":\"key\",\"target\":null,\"text\":null,\"keys\":\"return\",\"app\":null,\"direction\":null,\"doneWhen\":\"the Calculator display shows 84\",\"risky\":false}]}"}
    """#

    static let claudeVersion = "2.1.347 (Claude Code)\n"
    static let codexVersion = "codex-cli 0.164.0\n"
    static let codexLoggedIn = "Logged in using ChatGPT\n"
    /// `CODEX_HOME=<empty> codex login status`, exit 1.
    static let codexLoggedOut = "Not logged in\n"
    /// `agentapi new-conversation` without the environment variables, exit 1.
    static let antigravityNoAddress = """
    {
      "error": "ANTIGRAVITY_LS_ADDRESS is not set"
    }
    """
    /// `codex exec` with an empty CODEX_HOME (signed out), exit 1. The retries take about 4 s.
    static let codexSignedOutStdout = #"""
    {"type":"thread.started","thread_id":"00000000-0000-0000-0000-000000000000"}
    {"type":"turn.started"}
    {"type":"error","message":"Reconnecting... 2/5 (unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: wss://api.openai.com/v1/responses, cf-ray: SCRUBBED)"}
    {"type":"error","message":"Reconnecting... 3/5 (unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: wss://api.openai.com/v1/responses, cf-ray: SCRUBBED)"}
    {"type":"error","message":"Reconnecting... 4/5 (unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: wss://api.openai.com/v1/responses, cf-ray: SCRUBBED)"}
    {"type":"error","message":"Reconnecting... 5/5 (unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: wss://api.openai.com/v1/responses, cf-ray: SCRUBBED)"}
    {"type":"item.completed","item":{"id":"item_0","type":"error","message":"Falling back from WebSockets to HTTPS transport. unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: wss://api.openai.com/v1/responses, cf-ray: SCRUBBED"}}
    {"type":"error","message":"Reconnecting... 1/5 (unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: https://api.openai.com/v1/responses, cf-ray: SCRUBBED, request id: req_SCRUBBED)"}
    {"type":"error","message":"Reconnecting... 2/5 (unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: https://api.openai.com/v1/responses, cf-ray: SCRUBBED, request id: req_SCRUBBED)"}
    {"type":"error","message":"Reconnecting... 3/5 (unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: https://api.openai.com/v1/responses, cf-ray: SCRUBBED, request id: req_SCRUBBED)"}
    {"type":"error","message":"Reconnecting... 4/5 (unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: https://api.openai.com/v1/responses, cf-ray: SCRUBBED, request id: req_SCRUBBED)"}
    {"type":"error","message":"Reconnecting... 5/5 (unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: https://api.openai.com/v1/responses, cf-ray: SCRUBBED, request id: req_SCRUBBED)"}
    {"type":"error","message":"unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: https://api.openai.com/v1/responses, cf-ray: SCRUBBED, request id: req_SCRUBBED"}
    {"type":"turn.failed","error":{"message":"unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: https://api.openai.com/v1/responses, cf-ray: SCRUBBED, request id: req_SCRUBBED"}}
    """#
    static let codexSignedOutStderr = """
    2026-12-15T00:44:24.616754Z ERROR codex_api::endpoint::responses_websocket: failed to connect to websocket: HTTP error: 401 Unauthorized, url: wss://api.openai.com/v1/responses
    """

    // MARK: Shaped

    static func claudeResult(isError: Bool, status: Int?, result: String, subtype: String = "success",
                             structured: String? = nil, stopReason: String = "end_turn") -> String {
        let escaped = String(decoding: try! JSONEncoder().encode(result), as: UTF8.self)
        return #"{"type":"result","subtype":"\#(subtype)","is_error":\#(isError),"api_error_status":\#(status.map(String.init) ?? "null"),"#
            + #""duration_ms":1200,"num_turns":1,"stop_reason":"\#(stopReason)","result":\#(escaped),"#
            + #""structured_output":\#(structured ?? "null"),"session_id":"00000000-0000-0000-0000-000000000000"}"#
    }

    static let claudeSignedOut = claudeResult(isError: true, status: 401,
                                              result: "Failed to authenticate. API Error: 401 {\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"OAuth token has expired.\"}}")
    static let claudeRateLimited = claudeResult(isError: true, status: 429, result: "API Error: Request rejected (429) · rate limit")
    static let claudeOverloaded = claudeResult(isError: true, status: 529, result: "API Error: Repeated 529 Overloaded errors")
    static let claudeForbidden = claudeResult(isError: true, status: 403, result: "API Error: 403 forbidden")
    static let claudeTextOnly = claudeResult(isError: false, status: nil, result: """
    Here is the plan:
    ```json
    {"reply":"Done soon","steps":[{"kind":"open_app","target":null,"text":null,"keys":null,"app":"Notes","direction":null,"doneWhen":"Notes is in front","risky":false}]}
    ```
    """)
    static let claudeNotLoggedIn = """
    {
      "loggedIn": false,
      "authMethod": "none",
      "apiProvider": "firstParty"
    }
    """
    static let claudeHelp = "Usage: claude [options]\n" + ClaudeCodeBrain.requiredFlags.map { "  \($0) <value>  something" }
        .joined(separator: "\n")
    static let codexExecHelp = "Usage: codex exec [OPTIONS]\n" + CodexBrain.requiredFlags.map { "  \($0) <value>" }
        .joined(separator: "\n")

    static let calculatorPlan = Plan(reply: nil, steps: [
        Step(kind: .openApp, app: "Calculator", doneWhen: "a Calculator window is in front"),
        Step(kind: .type, text: "12*7"),
        Step(kind: .wait, doneWhen: "the Calculator display shows 84"),
    ])
}
