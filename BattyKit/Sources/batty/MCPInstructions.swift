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
             line: "Status views: `pane_split` with `view` and `unique: true`, not printed output."),
        Hint(tools: ["pane_split", "pane_wait"], arguments: ["command", "wait"], value: nil,
             line: "A command in a new Pane: `pane_split` with `command`; `wait: true` returns `exitCode` (non-zero is not a tool error). Needs the user's input (y/N, sudo, a login)? Split without `wait`, tell the user which Pane and what to answer, then `pane_wait`; never pipe or type an answer for them."),
        Hint(tools: ["pane_wait", "pane_state"], arguments: [], value: nil,
             line: "`pane_wait` also resumes a timed-out `wait`; `pane_state` checks without blocking; neither sends input."),
        Hint(tools: ["list"], arguments: ["scope", "self"], value: "panes",
             line: "Your Session's Panes: `list` with `scope` panes and `self: true`."),
        Hint(tools: ["server_start", "server_share"], arguments: [], value: nil,
             line: "Dev servers: `server_start` (or `server_share` if one already runs); don't open a browser yourself."),
        Hint(tools: ["server_stop"], arguments: ["close-terminal"], value: nil,
             line: "`server_stop` closes its Process Status Pane (`close-terminal`: the terminal too)."),
        Hint(tools: ["server_list", "server_wait"], arguments: ["name"], value: nil,
             line: "Another Session's server: `server_list` (`name`); `server_wait` by `name` or `port` until it listens."),
        Hint(tools: ["server_serve"], arguments: ["open"], value: nil,
             line: "Static sites: `server_serve` (`open: true`), never `python3 -m http.server`."),
        Hint(tools: ["project_create", "background_list"], arguments: ["from-session", "opacity"], value: nil,
             line: "Save this Session as a Project: `project_create` with `from-session`, `symbol-name`, `color-hex` (the folder's accent), a `background_list` image (`opacity` 10-20 for low); check the reply's look."),
        Hint(tools: ["notify", "session_remind", "bell_list", "bell_jump"], arguments: [], value: nil,
             line: "Attention: `notify`; later: `session_remind`; what rang: `bell_list`, then `bell_jump`."),
        Hint(tools: ["pane_close", "session_close"], arguments: ["pane"], value: nil,
             line: "Close what you open: `pane_close` with `pane`, `session_close` with `session`."),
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
        lines.append("These tools mirror the `\(cliName)` CLI (tool name = verb path with underscores; a positional parameter is a bare CLI argument: `\(cliName) list panes`); `capabilities` lists them all.")
        lines += applicableHints(catalog: catalog).map { "- " + $0.line }
        return lines.joined(separator: "\n")
    }
}
