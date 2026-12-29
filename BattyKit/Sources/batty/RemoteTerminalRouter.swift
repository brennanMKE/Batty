// RemoteTerminalRouter.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteTerminalRouter")

/// A command whose refusal differs with `--from-session`.
protocol FromSessionCommand {
    nonisolated var usesFromSession: Bool { get }
    nonisolated var namesSession: Bool { get }
}

/// Applies `RemoteVerbTable` before a command runs, so that no verb decides
/// for itself what it does in a remote terminal.
nonisolated enum RemoteTerminalRouter {
    /// The path `batty capabilities` lists the command under; nil for a noun
    /// and for ArgumentParser's own help command, which only print help, and for the hidden `pane-gate`.
    static func verbPath(of type: ParsableCommand.Type, root: ParsableCommand.Type = BattyCLI.self) -> String? {
        func search(_ nodes: [ParsableCommand.Type], prefix: [String]) -> String? {
            for node in nodes {
                let config = node.configuration
                guard config.shouldDisplay else { continue }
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

    /// Running the command and sending it are exclusive: a verb that was sent
    /// never runs here, whatever comes back.
    enum Route {
        case run
        case send(any ChannelCommand, BelfryTerminalContext, without: String?)
        case pane(any RemotePaneCommand, BelfryTerminalContext)
    }

    /// Reports why and throws `ExitCode.failure` when the command is refused.
    /// Outside a remote terminal only `--on` is.
    static func route(
        _ command: ParsableCommand,
        root: ParsableCommand.Type = BattyCLI.self,
        environment: [String: String],
        channel: (any RemoteChannelTransport)?,
        opensPanes: Bool = false,
        flags: FeatureFlags = .current,
        report: (String) -> Void
    ) throws -> Route {
        var remote: BelfryTerminalContext?
        if case let .remoteTerminal(context) = AgentContextNote.resolve(environment: environment) { remote = context }
        let path = verbPath(of: type(of: command), root: root)
        let source = command as? FromSessionCommand

        if let path, let target = (command as? RemoteTargetCommand)?.on {
            guard flags.listsRemoteCLI else {
                report("batty: --on isn't available in this build")
                throw ExitCode.failure
            }
            guard let remote else {
                report(onOutsideMessage(path: path))
                throw ExitCode.failure
            }
            if target == .host {
                // Without an id, the server's Batty would take its own focused Session.
                if let source, source.usesFromSession, !source.namesSession {
                    report(onHostNeedsSessionMessage(context: remote))
                    throw ExitCode.failure
                }
                logger.notice("route: \(path, privacy: .public) on the server's Batty")
                return .run
            }
        }

        guard let remote, let path else { return .run }
        if channel != nil, case let .client(route) = RemoteVerbTable.rules[path], let sendable = command as? any ChannelCommand {
            switch route {
            case .channel(_, let without): return .send(sendable, remote, without: without)
            case .terminalOutput: return .send(sendable, remote, without: nil)
            case .pane, .notBuilt, .hello: break
            }
        }
        if channel != nil, opensPanes, case .client(.pane) = RemoteVerbTable.rules[path], let pane = command as? any RemotePaneCommand {
            return .pane(pane, remote)
        }
        guard let message = RemoteVerbTable.refusalMessage(path: path, fromSession: source?.usesFromSession ?? false, context: remote) else { return .run }
        logger.notice("route: refused \(path, privacy: .public) in a remote terminal")
        report(message)
        throw ExitCode.failure
    }

    static func onOutsideMessage(path: String, own: ServiceNames.Variant = ServiceNames.current) -> String {
        "batty: `--on` is only for a remote terminal; here `\(own.cliCommandName) \(path)` already uses \(own.appProductName) on this Mac."
    }

    static func onHostNeedsSessionMessage(context: BelfryTerminalContext, own: ServiceNames.Variant = ServiceNames.current) -> String {
        "batty: `--from-session` with `--on host` needs `--session <id>`: this terminal isn't in a Session of \(own.appProductName) on \(context.hostLabel)."
    }
}
