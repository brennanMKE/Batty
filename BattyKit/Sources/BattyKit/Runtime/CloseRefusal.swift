// CloseRefusal.swift

import Foundation

/// The failure text for a CLI/MCP close refused because a tracked command runs.
nonisolated enum CloseRefusal {
    static let maxCommandLength = 60

    static func message(scope: String, commands: [String]) -> String {
        guard let first = commands.first else {
            return "\(scope) is running a command; pass --force (MCP force: true) to end it and close"
        }
        let others = commands.count - 1
        let shown = display(first)
        if others == 0 {
            return "\(scope) is running \(shown); pass --force (MCP force: true) to end it and close"
        }
        let more = others == 1 ? "1 more command" : "\(others) more commands"
        return "\(scope) is running \(shown) and \(more); pass --force (MCP force: true) to end them and close"
    }

    static func display(_ command: String) -> String {
        let line = command.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? command
        guard line.count > maxCommandLength else { return line }
        return String(line.prefix(maxCommandLength)) + "…"
    }
}
