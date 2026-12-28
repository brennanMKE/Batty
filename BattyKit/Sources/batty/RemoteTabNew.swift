// RemoteTabNew.swift

import BattyXPCCore

extension TabNewCommand: RemotePaneCommand {
    nonisolated static let remotePaneProblem = "`--pane` can't be used in a remote terminal; the new Tab opens in this terminal's Pane"

    /// Why this Tab can't be opened in a remote terminal, or nil.
    nonisolated var remoteProblem: String? {
        if pane != nil { return Self.remotePaneProblem }
        return CommandWaitCLI.validationError(wait: wait, timeout: timeout, command: command)
            ?? CommandNotifyCLI.validationError(notify: notify, command: command, view: nil)
    }

    nonisolated func run(in remote: RemotePane) throws {
        try remote.split(.init(
            command: command, cwd: cwd, place: .tab(isBackground: background),
            waitSeconds: wait ? timeout ?? CommandWaitDefaults.timeoutSeconds : nil, notify: notify, json: json, problem: remoteProblem))
    }
}
