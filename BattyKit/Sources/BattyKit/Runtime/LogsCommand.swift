// LogsCommand.swift

import Foundation

/// The `log stream` and `log show` commands a local Logs Pane runs: an absolute path and argv,
/// never a shell, so the predicate reaches `log` as one argument whatever it holds.
nonisolated enum LogsCommand {
    static let executable = URL(fileURLWithPath: "/usr/bin/log")

    static func arguments(_ settings: LogsStreamSettings) -> [String] {
        ["stream", "--style", "ndjson", "--level", settings.level.rawValue, "--predicate", settings.predicate]
    }

    /// `log show` over `[since, until]`, widened to whole seconds (`@unixtime` takes no fraction),
    /// with the same level flags a Belfry server uses for `show`.
    static func showArguments(_ settings: LogsStreamSettings, since: Date, until: Date) -> [String] {
        let start = Int64(since.timeIntervalSince1970.rounded(.down))
        let end = Int64(until.timeIntervalSince1970.rounded(.up))
        var arguments = ["show", "--style", "ndjson", "--start", "@\(start)", "--end", "@\(end)"]
        if settings.level == .info || settings.level == .debug { arguments.append("--info") }
        if settings.level == .debug { arguments.append("--debug") }
        return arguments + ["--predicate", settings.predicate]
    }
}
