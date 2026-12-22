// RemoteTerminalRouter.swift

import ArgumentParser
import BattyCLICore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteTerminalRouter")

/// A command whose refusal differs with `--from-session`.
protocol FromSessionCommand {
    nonisolated var usesFromSession: Bool { get }
}

/// Applies `RemoteVerbTable` before a command runs, so that no verb decides
/// for itself what it does in a remote terminal.
nonisolated enum RemoteTerminalRouter {
    /// The path `batty capabilities` lists the command under; nil for a noun
    /// and for ArgumentParser's own help command, which only print help.
    static func verbPath(of type: ParsableCommand.Type, root: ParsableCommand.Type = BattyCLI.self) -> String? {
        func search(_ nodes: [ParsableCommand.Type], prefix: [String]) -> String? {
            for node in nodes {
                let config = node.configuration
                let path = prefix + [config.commandName ?? String(describing: node)]
                if config.subcommands.isEmpty {
                    if node == type { return path.joined(separator: " ") }
                } else if let found = search(config.subcommands, prefix: path) {
                    return found
                }
            }
            return nil
        }
        return search(root.configuration.subcommands, prefix: [])
    }

    /// Reports why and throws `ExitCode.failure` when the command is refused
    /// in a remote terminal; does nothing anywhere else.
    static func check(_ command: ParsableCommand, environment: [String: String], report: (String) -> Void) throws {
        guard case let .remoteTerminal(context) = AgentContextNote.resolve(environment: environment),
              let path = verbPath(of: type(of: command))
        else { return }
        let fromSession = (command as? FromSessionCommand)?.usesFromSession ?? false
        guard let message = RemoteVerbTable.refusalMessage(path: path, fromSession: fromSession, context: context) else { return }
        logger.notice("check: refused \(path, privacy: .public) in a remote terminal")
        report(message)
        throw ExitCode.failure
    }
}
