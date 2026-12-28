// RemoteTabNew.swift

import BattyXPCCore

extension TabNewCommand: RemotePaneCommand {
    /// Why this Tab can't be opened in a remote terminal, or nil.
    nonisolated var remoteProblem: String? {
        CommandWaitCLI.validationError(wait: wait, timeout: timeout, command: command)
            ?? CommandNotifyCLI.validationError(notify: notify, command: command, view: nil)
    }

    nonisolated func run(in remote: RemotePane) throws {
        try remote.split(.init(
            command: command, cwd: cwd, place: .tab(isBackground: background),
            waitSeconds: wait ? timeout ?? CommandWaitDefaults.timeoutSeconds : nil, notify: notify, pane: pane, json: json, problem: remoteProblem))
    }
}
