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
        abstract: "In a remote terminal: show other terminals of this server beside this one, the first in front, in the Batty the user is looking at.",
        discussion: """
            Takes up to \(ChannelLimits.shownTerminals) ids and opens them at once, without a question. The first one shown comes to the front of Batty's window with the keys, whatever was there, also one that this Session shows already. Batty itself doesn't come in front of other apps. While the user types in a text field or a dialog is open, the terminals open behind it; stderr and `focused` in the JSON then say so, with the reason.
            It succeeds or fails in about 3 seconds.
            With one id, prints the id of its Tab; with several, a line with the terminal's id and the Tab's for each that is shown. Closing a Tab doesn't end its terminal.
            It takes control from nobody: a terminal that another Mac, another program, an agent or another Tab controls opens only to watch, and so does one that needs a sign-in. stderr then says so, and its role is observer in the JSON; the user can choose Take Control. stderr also names each that isn't shown.
            Exit codes: 0 all are shown; 1 it can't be asked for here; 3 no Batty controls this terminal; 4 turned off, busy, too many or failed, so none is; 5 no answer; 11 too many requests, try later; 12 a Batty before 1.6.11 still asks the user, in the speech bubble on this terminal's Tab, so don't ask again at once; 14 some are shown and some aren't.
            Example: batty terminal show t-0a1b2c3d t-4e5f6a7b --split right
            """
    )

    nonisolated static let idHelp = "The full ids of 1 to \(ChannelLimits.shownTerminals) terminals, as `belfry create` prints them."
    nonisolated static let observeHelp = "Open them only to watch. Without it the user can also type in each one that Batty may control."
    nonisolated static let splitHelp = "Split Panes instead of opening Tabs: right stacks a Pane for each terminal on the right; down takes one terminal only."
    nonisolated static let reasonHelp = "Why the user is needed, at most \(ChannelLimits.showReason) characters. Only a Batty before 1.6.11 shows it; use `batty notify` to say it."

    nonisolated static let jsonHelp = "Emit JSON: changed, and for each of terminals its terminalID, state (opened, shown or notShown), tabID, paneID and role, or reason and message. The first one shown has focused: whether it is in front; if not, message says why."

    @Argument(help: ArgumentHelp(stringLiteral: TerminalShowCommand.idHelp))
    var ids: [String]

    @Flag(name: .long, help: ArgumentHelp(stringLiteral: TerminalShowCommand.observeHelp))
    var observe = false

    @Option(name: .long, help: ArgumentHelp(stringLiteral: TerminalShowCommand.splitHelp))
    var split: RemoteSplit?

    @Option(name: .long, help: ArgumentHelp(stringLiteral: TerminalShowCommand.reasonHelp))
    var reason: String?

    @Flag(name: .long, help: ArgumentHelp(stringLiteral: TerminalShowCommand.jsonHelp))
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
            "ids": CapabilitiesPropertyPayload(cliKind: .positional, type: "array", description: idHelp, required: true),
            "observe": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--observe"], type: "boolean", description: observeHelp, required: false, defaultValue: "false"),
            "split": CapabilitiesPropertyPayload(cliKind: .option, names: ["--split"], type: "string", description: splitHelp, required: false, enumValues: RemoteSplit.allCases.map(\.rawValue)),
            "reason": CapabilitiesPropertyPayload(cliKind: .option, names: ["--reason"], type: "string", description: reasonHelp, required: false),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: jsonHelp, required: false, defaultValue: "false"),
        ], required: ["ids"])
    }

    nonisolated static var agentNotes: String? {
        "When the user asks to bring a terminal forward, run this with its id. For terminals you started that need the user: name them all in one call. `focused` false: it isn't in front, and `message` says why; tell the user. `role` observer in the reply: they can only watch it. `notShown`: `message` says why. `waiting` (exit code 12): an older Batty asks the user first; don't ask again at once."
    }
}
