// RemotePaneSplit.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore

extension PaneSplitCommand: RemotePaneCommand {
    nonisolated static let remotePaneProblem = "`--pane` can't be used in a remote terminal; the new Pane opens beside this one"
    nonisolated static let remoteViewProblem = "views can't be opened from a remote terminal yet; ask the user to choose one in Batty on their Mac"

    /// Why this split can't be done in a remote terminal, or nil.
    nonisolated var remoteProblem: String? {
        let opensView = view.map { $0 != .terminal } ?? false
        if opensView || unique || pid != nil || path != nil || server != nil || predicate != nil || level != nil { return Self.remoteViewProblem }
        if pane != nil { return Self.remotePaneProblem }
        return CommandWaitCLI.validationError(wait: wait, timeout: timeout, command: command)
            ?? CommandNotifyCLI.validationError(notify: notify, command: command, view: view)
    }

    nonisolated func run(in remote: RemotePane) throws {
        try remote.split(.init(
            command: command, cwd: cwd, place: direction == .vertical ? .down : .right, waitSeconds: wait ? timeout ?? CommandWaitDefaults.timeoutSeconds : nil,
            notify: notify, json: json, problem: remoteProblem))
    }
}

extension PaneCloseCommand: RemotePaneCommand {
    nonisolated func run(in remote: RemotePane) throws { try remote.close(pane: pane, tab: nil, isSelf: self.`self`, force: force, json: json) }
}

extension TabCloseCommand: RemotePaneCommand {
    nonisolated func run(in remote: RemotePane) throws { try remote.close(pane: nil, tab: tab, isSelf: self.`self`, force: force, json: json) }
}
