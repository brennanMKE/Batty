// RemoteServerCommands.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation

extension ServerStartCommand: RemotePaneCommand, RemoteTargetCommand {
    nonisolated var remoteProblem: String? {
        url == nil ? RemoteServer.commandProblem(ShellCommandJoiner.join(command)) : RemoteServer.unavailable("--url")
    }

    nonisolated func run(in remote: RemotePane) throws {
        try RemoteServer(remote: remote).start(.init(
            program: .command(ShellCommandJoiner.join(command)), port: port, name: name, isDown: split == .down, pane: pane, cwd: cwd,
            opens: open, shares: tailnet, waitSeconds: wait ? timeout : nil, json: json, problem: remoteProblem))
    }
}

extension ServerServeCommand: RemotePaneCommand, RemoteTargetCommand {
    nonisolated func run(in remote: RemotePane) throws {
        let folder = PathArgument.absolute(dir ?? ".", currentDirectory: remote.tools.currentDirectory) ?? ""
        try RemoteServer(remote: remote).start(.init(
            program: .folder(folder, reloads: !noInject, engine: engine), port: port, isDown: split == .down, pane: pane,
            opens: open, shares: tailnet, waitSeconds: wait ? timeout ?? 60 : nil, json: json))
    }
}

extension ServerListCommand: RemotePaneCommand, RemoteTargetCommand {
    nonisolated func run(in remote: RemotePane) throws {
        let flag = session != nil ? "--session" : self.`self` ? "--self" : nil
        try RemoteServer(remote: remote).list(name: name, problem: flag.map(RemoteServer.unavailable), json: json)
    }
}

extension ServerWaitCommand: RemotePaneCommand, RemoteTargetCommand {
    nonisolated func run(in remote: RemotePane) throws {
        try RemoteServer(remote: remote).wait(id: id.flatMap(UUID.init(uuidString:)), port: port, name: name, seconds: timeout, json: json)
    }
}

extension ServerStopCommand: RemotePaneCommand, RemoteTargetCommand {
    nonisolated func run(in remote: RemotePane) throws {
        try RemoteServer(remote: remote).stop(id: id.flatMap(UUID.init(uuidString:)), port: port, json: json)
    }
}

extension ServerRestartCommand: RemoteTargetCommand {}
extension ServerShareCommand: RemoteTargetCommand {}
extension ServerUnshareCommand: RemoteTargetCommand {}
extension ServerTailnetCommand: RemoteTargetCommand {}

nonisolated extension RemoteServer {
    static func unavailable(_ option: String) -> String { "`\(option)` can't be used in a remote terminal" }

    /// Belfry shows the command as the terminal's name, so it has the limits of `--command`.
    static func commandProblem(_ command: String) -> String? {
        RemotePane.commandProblem(command)?.replacingOccurrences(of: "--command", with: "the server's command")
    }
}
