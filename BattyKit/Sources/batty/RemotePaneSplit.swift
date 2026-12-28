// RemotePaneSplit.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation

extension PaneSplitCommand: RemotePaneCommand {
    nonisolated static let remotePaneProblem = "`--pane` can't be used in a remote terminal; the new Pane opens beside this one"
    nonisolated static let remoteServerProblem = "`--server` can't be used in a remote terminal; a view reads this terminal's server"

    /// Why this split can't be done in a remote terminal, or nil.
    nonisolated var remoteProblem: String? {
        if pane != nil { return Self.remotePaneProblem }
        if server != nil { return Self.remoteServerProblem }
        if let view, view != .terminal, !ChannelPaneSplit.views.contains(view) {
            return "--view \(view.rawValue) can't read a server, so it can't be opened from a remote terminal"
        }
        return Self.commandViewError(command: command, view: view)
            ?? Self.waitViewError(wait: wait, unique: unique, view: view)
            ?? CommandWaitCLI.validationError(wait: wait, timeout: timeout, command: command)
            ?? CommandNotifyCLI.validationError(notify: notify, command: command, view: view)
            ?? Self.uniqueError(unique: unique, view: view)
            ?? Self.cwdValidationError(cwd: cwd, view: view)
            ?? Self.pidError(pid: pid, view: view)
            ?? Self.pathError(path: path, view: view)
            ?? Self.logsOptionsValidationError(predicate: predicate, level: level, view: view, flags: .current)
    }

    nonisolated func run(in remote: RemotePane) throws {
        if let view, view != .terminal {
            return try remote.openView(.init(
                kind: view, isDown: direction == .vertical, path: path, isUnique: unique, pid: pid,
                predicate: predicate?.trimmingCharacters(in: .whitespacesAndNewlines), level: level, json: json, problem: remoteProblem))
        }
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
