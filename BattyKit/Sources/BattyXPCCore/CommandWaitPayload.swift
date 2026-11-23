// CommandWaitPayload.swift

import Foundation

/// How a `--wait` on `pane split -c` or `tab new -c` ended.
public nonisolated enum CommandWaitResult: String, Codable, Sendable, Equatable {
    case exited
    case timedOut
    case shellNotReady
    case notStarted
    case tabClosed
}

public nonisolated enum CommandWaitDefaults {
    public static let timeoutSeconds: Double = 600
    /// How long the shell may take to report ready before the command is
    /// typed. Separate from the timeout, which counts from the typing.
    public static let startTimeoutSeconds: Double = 30
}
