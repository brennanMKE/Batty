// LogsCommand.swift

import Foundation

/// The `log stream` command a local Logs Pane runs: an absolute path and argv, never a shell, so
/// the predicate reaches `log` as one argument whatever it holds.
nonisolated enum LogsCommand {
    static let executable = URL(fileURLWithPath: "/usr/bin/log")

    static func arguments(_ settings: LogsStreamSettings) -> [String] {
        ["stream", "--style", "ndjson", "--level", settings.level.rawValue, "--predicate", settings.predicate]
    }
}
