// BattyCLI.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation

@main
struct BattyCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "batty",
        abstract: "Control Batty from the command line.",
        discussion: "Bare `batty` and `batty <path>` are shorthand for `batty new <path>`.",
        version: resolveAppVersion(),
        subcommands: subcommands(for: .current),
        defaultSubcommand: NewSessionCommand.self
    )

    static func main() {
        switch HelpRouting.route(Array(CommandLine.arguments.dropFirst())) {
        case .passThrough:
            runOrExit(nil)
        case .help(let arguments):
            runOrExit(arguments)
        case .unknownCommand(let name):
            fputs(HelpRouting.unknownCommandMessage(name) + "\n", stderr)
            exit(withError: ExitCode.validationFailure)
        case .unknownOption(let option):
            fputs(HelpRouting.unknownOptionMessage(option) + "\n", stderr)
            exit(withError: ExitCode.validationFailure)
        case .unavailable(let message):
            fputs(message + "\n", stderr)
            exit(withError: ExitCode.failure)
        }
    }

    private static func runOrExit(_ arguments: [String]?) {
        do {
            try dispatch(
                arguments, channel: RemoteChannel.live(environment: ProcessInfo.processInfo.environment),
                terminal: { RemoteNotify.live(context: $0, environment: $1) })
        } catch {
            exit(withError: error)
        }
    }

    /// ArgumentParser's `main(_:)` with the remote-terminal check between
    /// parsing and running. `root` is for tests of a verb this build doesn't
    /// list. `channel` and `terminal` have no defaults: a test
    /// run in a remote terminal would otherwise ask the user's own Batty or
    /// write to that terminal.
    static func dispatch(
        _ arguments: [String]?,
        root: ParsableCommand.Type = BattyCLI.self,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        channel: (any RemoteChannelTransport)?,
        terminal: (BelfryTerminalContext, [String: String]) -> RemoteNotify,
        wait: RemoteChannelWaitNotice = .live,
        output: (String) -> Void = { print($0) },
        report: (String) -> Void = { fputs($0 + "\n", stderr) },
        execute: (inout ParsableCommand) throws -> Void = { try $0.run() }
    ) throws {
        var command = try root.parseAsRoot(arguments)
        switch try RemoteTerminalRouter.route(command, root: root, environment: environment, channel: channel, report: report) {
        case .run:
            try execute(&command)
        case let .send(sendable, context, without):
            guard let channel else { throw ExitCode.failure }
            try RemoteChannelClient.run(
                sendable, without: without, context: context, transport: channel, wait: wait,
                otherRoute: { failure in
                    guard let notify = sendable as? NotifyCommand else { return false }
                    try notify.sendThroughTerminal(terminal(context, environment), after: failure, printOutput: output, printError: report)
                    return true
                },
                output: output, report: report)
        }
    }

    /// The CLI's variant is fixed at compile time, so production only passes
    /// `.current`; the flags are a parameter so tests can build the tree for
    /// any flag value.
    static func subcommands(for flags: FeatureFlags, channelIsBuilt: Bool = RemoteVerbTable.channelIsBuilt) -> [ParsableCommand.Type] {
        var commands: [ParsableCommand.Type] = [
            NewSessionCommand.self, PingCommand.self, StatusCommand.self, ListCommand.self,
            SessionNounCommand.self, PaneNounCommand.self, TabNounCommand.self, ProjectNounCommand.self,
            BackgroundNounCommand.self, ReminderNounCommand.self, BellNounCommand.self,
            ServerNounCommand.self,
        ]
        if flags.listsRemoteCLI { commands.append(RemoteNounCommand.self) }
        // Its one verb needs the channel; without it `batty terminal` opens a folder of that name.
        if flags.listsRemoteCLI, channelIsBuilt { commands.append(TerminalNounCommand.self) }
        commands += [IDCommand.self, NotifyCommand.self, MCPCommand.self, AgentNounCommand.self]
        commands.append(CapabilitiesCommand.self)
        return commands
    }
}
