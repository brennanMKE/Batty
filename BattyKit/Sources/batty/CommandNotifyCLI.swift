// CommandNotifyCLI.swift

import BattyXPCCore
import Foundation

/// `--notify` on `pane split -c` and `tab new -c` (#0709).
nonisolated enum CommandNotifyCLI {
    static let notifyDescription = "Ring the Bell Feed when the command exits, naming it and its exit status (e.g. \"deploy.sh exited 0\"). Needs -c/--command. Works with or without --wait."

    static func validationError(notify: Bool, command: String?, view: PaneContentKind?) -> String? {
        guard notify else { return nil }
        guard let command, !command.isEmpty else { return "--notify requires -c/--command" }
        if let view, view != .terminal { return "--notify is not valid with --view \(view.rawValue)" }
        return nil
    }

    static func notifyProperty() -> [String: CapabilitiesPropertyPayload] {
        ["notify": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--notify"], type: "boolean", description: notifyDescription, required: false, defaultValue: "false")]
    }

    static let notifyConflicts: [CapabilitiesConstraintPayload] = [
        .requires(parameter: "notify", requiresParameter: "command", allowedValues: nil, allowsOmission: false, description: "--notify requires -c/--command"),
    ]
}
