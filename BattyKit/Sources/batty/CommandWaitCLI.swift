// CommandWaitCLI.swift

import BattyCLICore
import BattyXPCCore
import Foundation

/// `--wait`/`--timeout` on `pane split -c` and `tab new -c` (#0668).
nonisolated enum CommandWaitCLI {
    static let waitDescription = "Type the command into a shell and wait for it to finish, then report its exit status. Needs bash or zsh. Blocks up to --timeout; MCP callers should pass a timeout below their client's tool-call limit. The command runs in a subshell, so `exit N` ends only the command and reports N; `cd` and `export` don't carry over into the Tab's shell. Exits 0 when the command exits 0, 9 when it exits non-zero, 10 when the wait ends without an exit status; the reply carries exitCode and waitResult."
    static let timeoutDescription = "Seconds --wait waits for the command to finish, counted from when it is typed, at most 86400. Defaults to 600. The shell gets up to 30 seconds more to start. The command keeps running after a timeout."

    static func validationError(wait: Bool, timeout: Double?, command: String?) -> String? {
        if let message = EmptyArgument.message(command, "--command") { return message }
        if let timeout {
            guard wait else { return "--timeout requires --wait" }
            if let error = WaitTimeout.validationError(timeout) { return "--timeout \(error)" }
        }
        if !wait, let command, LaunchCommandRule.containsLineBreak(command) {
            return LaunchCommandRule.newlineError
        }
        guard wait else { return nil }
        guard let command else { return "--wait requires -c/--command" }
        if command.contains("\n") || command.contains("\r") {
            return "--wait needs a single-line command"
        }
        return nil
    }

    /// The CLI's exit status and stderr line for a wait outcome.
    static func exit(for result: CommandWaitResult?, exitCode: Int?, timeoutSeconds: Double) -> (status: Int32, message: String?) {
        let failed = XPCExitCode.commandFailed
        let incomplete = XPCExitCode.waitIncomplete
        switch result {
        case nil:
            return (0, nil)
        case .exited:
            guard let exitCode else { return (incomplete, "command finished without an exit status") }
            return exitCode == 0 ? (0, nil) : (failed, "command exited \(exitCode)")
        case .timedOut:
            return (incomplete, "still running after \(format(timeoutSeconds)) seconds")
        case .shellNotReady:
            return (incomplete, "not started after \(format(CommandWaitDefaults.startTimeoutSeconds)) seconds: the shell has not reported ready (shell integration missing?)")
        case .notStarted:
            return (incomplete, "the command was not run")
        case .tabClosed:
            return (incomplete, "the tab closed before the command finished, so there is no exit status (its shell exited or the tab was closed)")
        }
    }

    static func clientTimeout(wait: Bool, timeout: Double?) -> TimeInterval {
        wait ? (timeout ?? CommandWaitDefaults.timeoutSeconds) + CommandWaitDefaults.startTimeoutSeconds + 10 : 3.0
    }

    static func waitProperties() -> [String: CapabilitiesPropertyPayload] {
        [
            "wait": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--wait"], type: "boolean", description: waitDescription, required: false, defaultValue: "false"),
            "timeout": CapabilitiesPropertyPayload(cliKind: .option, names: ["--timeout"], type: "number", description: timeoutDescription, required: false, defaultValue: "600", maximum: Int(WaitTimeout.maximumSeconds)),
        ]
    }

    static let waitConflicts: [CapabilitiesConstraintPayload] = [
        .requires(parameter: "wait", requiresParameter: "command", allowedValues: nil, allowsOmission: false, description: "--wait requires -c/--command"),
        .requires(parameter: "timeout", requiresParameter: "wait", allowedValues: ["true"], allowsOmission: false, description: "--timeout requires --wait"),
    ]

    private static func format(_ seconds: Double) -> String {
        seconds == seconds.rounded() ? String(Int(seconds)) : String(seconds)
    }
}
