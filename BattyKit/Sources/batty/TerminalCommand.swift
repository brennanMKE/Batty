// TerminalCommand.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation

/// Terminals of the server that the remote terminal running this runs on.
struct TerminalNounCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "terminal",
        abstract: "In a remote terminal: other terminals on its server.",
        subcommands: [TerminalShowCommand.self]
    )
}

struct TerminalShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "In a remote terminal: ask the user to open another terminal of this server beside this one, in the Batty they are looking at.",
        discussion: """
            The user is asked first, unless this terminal's Session shows it already; nothing opens before they allow it, and it never takes the focus. Prints the id of the Tab. Closing that Tab doesn't end the terminal.
            Batty may open it only to watch although you didn't ask for that; stderr then says so, and role is observer in the JSON.
            Exit codes: 0 opened, or shown already; 1 it can't be asked for here; 3 no Batty controls this terminal; 4 declined, busy or failed; 5 no answer; 11 too many requests, try later; 12 the question is still open, so don't ask again at once.
            Example: batty terminal show t-0a1b2c3d --reason "asks before it deletes a folder"
            """
    )

    nonisolated static let idHelp = "The terminal's full id, as `belfry create` prints it."
    nonisolated static let observeHelp = "Open it only to watch. Without it the user can also type in it, if Batty may control it."
    nonisolated static let splitHelp = "Open it in a new Pane to the right or below instead of a new Tab."
    nonisolated static let reasonHelp = "Why the user is needed, at most \(ChannelLimits.showReason) characters. Shown as what the program says."

    @Argument(help: ArgumentHelp(stringLiteral: TerminalShowCommand.idHelp))
    var id: String

    @Flag(name: .long, help: ArgumentHelp(stringLiteral: TerminalShowCommand.observeHelp))
    var observe = false

    @Option(name: .long, help: ArgumentHelp(stringLiteral: TerminalShowCommand.splitHelp))
    var split: RemoteSplit?

    @Option(name: .long, help: ArgumentHelp(stringLiteral: TerminalShowCommand.reasonHelp))
    var reason: String?

    @Flag(name: .long, help: "Emit JSON (terminalID, tabID, paneID, role, changed).")
    var json = false

    nonisolated static func outsideMessage(own: ServiceNames.Variant = ServiceNames.current) -> String {
        "batty: `\(own.cliCommandName) terminal show` works only in a remote terminal; use `\(own.cliCommandName) remote attach`"
    }

    /// Reached only outside a remote terminal: in one, the request is sent or refused before this.
    nonisolated func run() throws {
        fputs(Self.outsideMessage() + "\n", stderr)
        throw ExitCode.failure
    }
}

extension TerminalShowCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "id": CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: idHelp, required: true),
            "observe": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--observe"], type: "boolean", description: observeHelp, required: false, defaultValue: "false"),
            "split": CapabilitiesPropertyPayload(cliKind: .option, names: ["--split"], type: "string", description: splitHelp, required: false, enumValues: RemoteSplit.allCases.map(\.rawValue)),
            "reason": CapabilitiesPropertyPayload(cliKind: .option, names: ["--reason"], type: "string", description: reasonHelp, required: false),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON (terminalID, tabID, paneID, role, changed).", required: false, defaultValue: "false"),
        ], required: ["id"])
    }

    nonisolated static var agentNotes: String? {
        "For a terminal you started that needs the user. `role` observer in the reply: they can only watch it. `waiting` (exit code 12): they haven't decided yet; don't ask again at once."
    }
}
