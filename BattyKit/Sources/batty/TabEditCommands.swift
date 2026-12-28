// TabEditCommands.swift

import ArgumentParser
import BattyXPCCore
import Foundation

/// `batty tab rename`: the Tab chip's inline rename, or its Reset.
struct TabRenameCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rename",
        abstract: "Rename a tab, or reset it to its automatic name.",
        discussion: """
        Give a new title, or --reset to return the tab to its automatic name. \
        Prints nothing unless --json. An unknown tab id exits 4.
        """
    )

    static let nameOrResetMessage = "give a title or --reset, not both"
    static let blankTitleMessage = "the title can't be empty; use --reset to clear it"

    @Argument(help: "The new title.")
    var title: String?

    @Option(name: .long, help: "Tab id. Falls back to BATTY_TAB_ID, then the focused tab, when omitted; fails when the focused pane is not a terminal.")
    var tab: String?

    @Flag(name: .long, help: "Reset the tab to its automatic name.")
    var reset = false

    @Flag(name: .long, help: "Emit the tab id and its shown title as JSON.")
    var json = false

    func validate() throws {
        guard (title != nil) != reset else { throw ValidationError(Self.nameOrResetMessage) }
        if let title, title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError(Self.blankTitleMessage)
        }
    }

    nonisolated func run() throws {
        let request = TabRenameRequest(tabID: try resolveTabFlag(tab), title: reset ? nil : title)
        try runEditVerb(verb: XPCVerb.tabRename, request: request, replyType: TabRenameReply.self, json: json)
    }
}

extension TabRenameCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(
            properties: [
                "title": CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: "The new title.", required: false),
                "tab": CapabilitiesPropertyPayload(cliKind: .option, names: ["--tab"], type: "string", description: "Tab id. Falls back to BATTY_TAB_ID, then the focused tab, when omitted; fails when the focused pane is not a terminal.", required: false),
                "reset": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--reset"], type: "boolean", description: "Reset the tab to its automatic name.", required: false, defaultValue: "false"),
                "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit the tab id and its shown title as JSON.", required: false, defaultValue: "false"),
            ],
            conflicts: [.mutuallyExclusive(["title", "reset"], description: nameOrResetMessage)]
        )
    }
}

/// `batty tab close`: the Tab chip's close button, without its
/// confirmation sheet.
struct TabCloseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "close",
        abstract: "Close a tab.",
        discussion: """
        Closing a pane's last tab closes the pane, and closing a session's \
        last tab closes the session. A tab running a command Batty started \
        (-c, --wait) is refused (exit 4) unless --force; a command typed in \
        the shell isn't detected and closes without asking. Run on the Mac \
        that shows them, it never ends a remote terminal: it keeps running. \
        Run in a remote terminal, it closes a tab that `tab new` or `pane \
        split` opened there and ends its terminal. The app's last \
        tab is refused too, even with --force. Refusals and \
        an unknown tab id exit 4. Closing deletes the tab's Bell Feed rows \
        (removedBellCount in --json). Prints nothing unless --json. Takes --tab \
        <id> or --self and never falls back, so a missing id can't close \
        the tab this command runs in.
        """
    )

    static let missingTargetMessage = "pass --tab <id>, or --self to close the tab this command runs in"
    static let bothMessage = "pass --tab <id> or --self, not both"

    @Option(name: .long, help: "Tab id to close (from `list --json`). Required unless --self.")
    var tab: String?

    @Flag(name: .customLong("self"), help: "Close the tab this command runs in (BATTY_TAB_ID).")
    var `self` = false

    @Flag(name: .long, help: "End a running command Batty started (-c or --wait) by closing its terminal, as closing the window would, instead of refusing. The reply doesn't wait for the command to exit.")
    var force = false

    @Flag(name: .long, help: "Emit the tab id and whether its pane and session closed and the Bell Feed rows removed as JSON.")
    var json = false

    nonisolated func validate() throws {
        try validateCloseTarget(flag: tab, isSelf: self.`self`, missing: Self.missingTargetMessage, both: Self.bothMessage)
    }

    nonisolated func run() throws {
        let tabID = try resolveCloseTarget(flag: tab, isSelf: self.`self`, flagName: "tab", environmentKey: .tabID)
        try runEditVerb(verb: XPCVerb.tabClose, request: TabCloseRequest(tabID: tabID, force: force), replyType: TabCloseReply.self, json: json)
    }
}

extension TabCloseCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "A Pane's last Tab closes the Pane; a Session's last, the Session. Refused for the app's last Tab, or while its command runs unless force." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "tab": CapabilitiesPropertyPayload(cliKind: .option, names: ["--tab"], type: "string", description: "Tab id to close (from `list --json`). Required unless --self.", required: false),
            "self": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--self"], type: "boolean", description: "Close the tab this command runs in (BATTY_TAB_ID).", required: false, defaultValue: "false"),
            "force": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--force"], type: "boolean", description: "End a running command Batty started (-c or --wait) by closing its terminal, as closing the window would, instead of refusing. The reply doesn't wait for the command to exit.", required: false, defaultValue: "false"),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit the tab id and whether its pane and session closed and the Bell Feed rows removed as JSON.", required: false, defaultValue: "false"),
        ], conflicts: [
            .exactlyOne(["tab", "self"], description: missingTargetMessage),
        ])
    }
}
