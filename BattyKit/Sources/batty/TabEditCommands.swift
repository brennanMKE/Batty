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
        """,
        helpNames: .long
    )

    static let nameOrResetMessage = "give a title or --reset, not both"
    static let blankTitleMessage = "the title can't be empty; use --reset to clear it"

    @Argument(help: "The new title.")
    var title: String?

    @Option(name: .long, help: "Tab id. Falls back to BATTY_TAB_ID, then the focused tab, when omitted.")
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
                "tab": CapabilitiesPropertyPayload(cliKind: .option, names: ["--tab"], type: "string", description: "Tab id. Falls back to BATTY_TAB_ID, then the focused tab, when omitted.", required: false),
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
        last tab closes the session. A tab with a running process is \
        refused, since the CLI can't show the confirmation the app would; \
        there is no --force. The app's last tab is refused too. Refusals and \
        an unknown tab id exit 4. Prints nothing unless --json.
        """,
        helpNames: .long
    )

    @Option(name: .long, help: "Tab id. Falls back to BATTY_TAB_ID, then the focused tab, when omitted.")
    var tab: String?

    @Flag(name: .long, help: "Emit the tab id and whether its pane and session closed as JSON.")
    var json = false

    nonisolated func run() throws {
        try runEditVerb(verb: XPCVerb.tabClose, request: TabCloseRequest(tabID: try resolveTabFlag(tab)), replyType: TabCloseReply.self, json: json)
    }
}

extension TabCloseCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "tab": CapabilitiesPropertyPayload(cliKind: .option, names: ["--tab"], type: "string", description: "Tab id. Falls back to BATTY_TAB_ID, then the focused tab, when omitted.", required: false),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit the tab id and whether its pane and session closed as JSON.", required: false, defaultValue: "false"),
        ])
    }
}
