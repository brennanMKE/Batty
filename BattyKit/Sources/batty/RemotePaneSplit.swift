// RemotePaneSplit.swift

import ArgumentParser
import BattyCLICore

extension PaneSplitCommand: RemotePaneCommand {
    nonisolated static let remotePaneProblem = "`--pane` can't be used in a remote terminal; the new Pane opens beside this one"
    nonisolated static let remoteWaitProblem = "`--wait` can't be used in a remote terminal yet; run `pane split --command`, then `pane wait --pane <id>`"
    nonisolated static let remoteNotifyProblem = "`--notify` can't be used in a remote terminal yet; run `pane wait --pane <id>`, then `notify --title <text>`"
    nonisolated static let remoteViewProblem = "views can't be opened from a remote terminal yet; ask the user to choose one in Batty on their Mac"

    /// Why this split can't be done in a remote terminal, or nil.
    nonisolated var remoteProblem: String? {
        let opensView = view.map { $0 != .terminal } ?? false
        if opensView || unique || pid != nil || path != nil || server != nil || predicate != nil || level != nil { return Self.remoteViewProblem }
        if pane != nil { return Self.remotePaneProblem }
        if wait || timeout != nil { return Self.remoteWaitProblem }
        return notify ? Self.remoteNotifyProblem : nil
    }

    nonisolated func run(in remote: RemotePane) throws {
        try remote.split(.init(command: command, cwd: cwd, isVertical: direction == .vertical, json: json, problem: remoteProblem))
    }
}

extension PaneCloseCommand: RemotePaneCommand {
    nonisolated func run(in remote: RemotePane) throws { try remote.close(pane: pane, isSelf: self.`self`, force: force, json: json) }
}
