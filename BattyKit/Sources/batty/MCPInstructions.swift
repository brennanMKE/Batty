// MCPInstructions.swift

import BattyCLICore
import BattyXPCCore
import Foundation

/// The `instructions` an MCP host receives on `initialize`: who the agent is
/// in Batty, from `BATTY_*`, and which tool fits which task.
nonisolated enum MCPInstructions {
    /// Renders only when every tool exists and every one of `arguments` is a
    /// property of `tools[0]`; `value` is checked against `arguments.first`'s
    /// enum values, so a renamed verb or argument drops out of the text.
    struct Hint: Sendable, Equatable {
        let tools: [String]
        let arguments: [String]
        let value: String?
        let line: String
    }

    static let hints: [Hint] = [
        Hint(tools: ["pane_split"], arguments: ["view"], value: "git-status",
             line: "Status (git, processes, system metrics, LM Studio): `pane_split` with `view` (`git-status`, `process-status`, `system-metrics`, `lm-studio-dashboard`) and `unique: true`, not printed output."),
        Hint(tools: ["pane_split"], arguments: ["command", "wait"], value: nil,
             line: "A command in a new Pane: `pane_split` with `command` (`wait: true` returns its exit status). If it needs the user's input (y/N, sudo, a password, a login), run it this way and tell the user what to answer; never pipe or type an answer for them."),
        Hint(tools: ["pane_wait"], arguments: [], value: nil,
             line: "After a `wait` times out the command keeps running: `pane_wait` with `pane` resumes, `pane_state` checks without blocking; neither sends input."),
        Hint(tools: ["server_start", "server_share"], arguments: [], value: nil,
             line: "Dev servers: `server_start` (or `server_share` if one already runs); don't open a browser yourself."),
        Hint(tools: ["server_serve"], arguments: ["open"], value: nil,
             line: "Static sites: `server_serve` with `open: true`, never `python3 -m http.server`."),
        Hint(tools: ["project_create", "background_list"], arguments: ["layout-json"], value: nil,
             line: "Save a setup for the user: `background_list`, then `project_create` with `layout-json`, then `project_open`."),
        Hint(tools: ["project_create", "background_list"], arguments: ["from-session"], value: nil,
             line: "Save the user's Session as a Project: `project_create` with `from-session`; pick any SF Symbol (`symbol-name`), a `color-hex` from the folder's accent color, and an image from `background_list`."),
        Hint(tools: ["notify"], arguments: [], value: nil,
             line: "Get the user's attention: `notify`."),
        Hint(tools: ["session_remind"], arguments: [], value: nil,
             line: "Something for later: `session_remind`."),
        Hint(tools: ["bell_list", "bell_jump"], arguments: [], value: nil,
             line: "What rang: `bell_list`; go there: `bell_jump`."),
        Hint(tools: ["pane_close", "session_close"], arguments: ["pane"], value: nil,
             line: "Close the Panes and Sessions you open when done: `pane_close` with `pane`, `session_close` with `session`, the ids `pane_split` and `new` return."),
    ]

    static func applicableHints(catalog: MCPToolCatalog) -> [Hint] {
        hints.filter { hint in
            guard hint.tools.allSatisfy({ catalog.tool(named: $0) != nil }),
                  let first = hint.tools.first, let verb = catalog.verb(forToolName: first)
            else { return false }
            guard hint.arguments.allSatisfy({ verb.inputSchema.properties[$0] != nil }) else { return false }
            guard let first = hint.arguments.first, let property = verb.inputSchema.properties[first],
                  let value = hint.value, let allowed = property.enumValues
            else { return true }
            return allowed.contains(value)
        }
    }

    static func text(environment: [String: String], catalog: MCPToolCatalog, cliName: String, own: ServiceNames.Variant = ServiceNames.current) -> String {
        let outside = "You are not running in a Batty Pane (no BATTY_* environment). These tools act on Batty's focused Session, Tab or Pane unless you pass ids; use them only when the user asks for Batty."
        var lines: [String]
        switch AgentContextNote.resolve(environment: environment, own: own) {
        case let .otherApp(bundleID):
            lines = AgentContextNote.otherAppLines(bundleID: bundleID, own: own)
        case let .inBatty(context):
            lines = AgentContextNote.identityLines(context: context)
            lines.append("Tools given no Session, Tab or Pane act on this Pane, except the close tools, which need an id or `self: true`.")
        case .notInBatty:
            lines = [outside]
        case let .incomplete(description):
            lines = [outside, "BATTY_* is incomplete (\(description)); pass ids explicitly."]
        }
        lines.append("These tools mirror the `\(cliName)` CLI (tool name = verb path with underscores); call `capabilities` for the full vocabulary.")
        lines += applicableHints(catalog: catalog).map { "- " + $0.line }
        return lines.joined(separator: "\n")
    }
}
