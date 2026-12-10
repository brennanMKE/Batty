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
            main(nil)
        case .help(let arguments):
            main(arguments)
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

    /// The CLI's variant is fixed at compile time, so production only passes
    /// `.current`; the flags are a parameter so tests can build the tree for
    /// any flag value.
    static func subcommands(for flags: FeatureFlags) -> [ParsableCommand.Type] {
        var commands: [ParsableCommand.Type] = [
            NewSessionCommand.self, PingCommand.self, StatusCommand.self, ListCommand.self,
            SessionNounCommand.self, PaneNounCommand.self, TabNounCommand.self, ProjectNounCommand.self,
            BackgroundNounCommand.self, ReminderNounCommand.self, BellNounCommand.self,
            ServerNounCommand.self,
        ]
        if flags.listsRemoteCLI { commands.append(RemoteNounCommand.self) }
        commands += [IDCommand.self, NotifyCommand.self, MCPCommand.self, AgentNounCommand.self]
        commands.append(CapabilitiesCommand.self)
        return commands
    }
}
