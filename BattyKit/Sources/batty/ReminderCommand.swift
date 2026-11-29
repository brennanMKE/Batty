// ReminderCommand.swift

import ArgumentParser
import BattyXPCCore
import Foundation

/// `batty reminder`: a noun of its own because the list spans every
/// Session in every Window, like the Reminders popover. Setting a Reminder
/// stays `batty session remind`.
struct ReminderNounCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reminder",
        abstract: "List or cancel Reminders across every Session.",
        subcommands: [ReminderListCommand.self, ReminderCancelCommand.self]
    )
}

struct ReminderListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List pending and due Reminders.",
        discussion: """
        Lists due Reminders (newest first) and then pending ones (soonest \
        first), the Reminders popover's order, with each one's id for \
        `batty reminder cancel`. Lists every session's Reminders unless \
        --session or --self is given (no BATTY_SESSION_ID fallback). Read-only.
        """
    )

    @Option(name: .long, help: "Only this session's Reminders.")
    var session: String?

    @Flag(name: .customLong("self"), help: ArgumentHelp(stringLiteral: ListCommand.selfHelp))
    var `self` = false

    @Flag(name: .long, help: "Emit JSON (reminders with id, sessionID, sessionName, state, dueAt, note, kind, read).")
    var json = false

    func validate() throws {
        if session != nil && self.`self` { throw ValidationError(ListCommand.bothMessage) }
    }

    nonisolated func run() throws {
        let request = ReminderListRequest(sessionID: try listSessionFilter(session: session, isSelf: self.`self`, environment: ProcessInfo.processInfo.environment))
        try runEditVerb(verb: XPCVerb.reminderList, request: request, replyType: ReminderListReply.self, json: json) { reply in
            print(Self.table(reply.reminders))
        }
    }

    nonisolated static func table(_ reminders: [ReminderListEntry]) -> String {
        guard !reminders.isEmpty else { return "No Reminders." }
        let rows = reminders.map { ($0.state.rawValue, $0.id.uuidString, $0.sessionName ?? $0.sessionID.uuidString, $0.dueAt ?? "-", $0.note ?? "") }
        func width(_ header: String, _ values: [String]) -> Int { max(header.count, values.map(\.count).max() ?? 0) + 2 }
        let widths = [width("STATE", rows.map(\.0)), width("ID", rows.map(\.1)), width("SESSION", rows.map(\.2)), width("DUE", rows.map(\.3))]
        func pad(_ text: String, _ width: Int) -> String { text + String(repeating: " ", count: max(0, width - text.count)) }
        func line(_ a: String, _ b: String, _ c: String, _ d: String, _ e: String) -> String {
            (pad(a, widths[0]) + pad(b, widths[1]) + pad(c, widths[2]) + pad(d, widths[3]) + e)
                .trimmingCharacters(in: .whitespaces)
        }
        return ([line("STATE", "ID", "SESSION", "DUE", "NOTE")] + rows.map { line($0.0, $0.1, $0.2, $0.3, $0.4) })
            .joined(separator: "\n")
    }
}

extension ReminderListCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Lists every Session's Reminders unless session or self is given (no BATTY_SESSION_ID fallback); the reply echoes sessionID when filtered." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "session": CapabilitiesPropertyPayload(cliKind: .option, names: ["--session"], type: "string", description: "Only this session's Reminders.", required: false),
            "self": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--self"], type: "boolean", description: ListCommand.selfHelp, required: false, defaultValue: "false"),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON (reminders with id, sessionID, sessionName, state, dueAt, note, kind, read).", required: false, defaultValue: "false"),
        ], conflicts: [
            .mutuallyExclusive(["session", "self"], description: ListCommand.bothMessage),
        ])
    }
}

struct ReminderCancelCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cancel",
        abstract: "Cancel a pending Reminder or remove a due one.",
        discussion: """
        Takes a Reminder id from `batty reminder list`. A pending Reminder is \
        cancelled; a due one is removed, as Done does in the Reminders \
        popover. Prints nothing unless --json. An unknown id exits 4.
        """
    )

    static let idMessage = "the Reminder id must be a UUID from `batty reminder list`"

    @Argument(help: "The Reminder id from `batty reminder list`.")
    var id: String

    @Flag(name: .long, help: "Emit the id, session id and result (cancelled or removed) as JSON.")
    var json = false

    func validate() throws {
        guard UUID(uuidString: id) != nil else { throw ValidationError(Self.idMessage) }
    }

    nonisolated func run() throws {
        guard let reminderID = UUID(uuidString: id) else { throw ValidationError(Self.idMessage) }
        try runEditVerb(verb: XPCVerb.reminderCancel, request: ReminderCancelRequest(id: reminderID), replyType: ReminderCancelReply.self, json: json)
    }
}

extension ReminderCancelCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(
            properties: [
                "id": CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: "The Reminder id from `batty reminder list`.", required: true),
                "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit the id, session id and result (cancelled or removed) as JSON.", required: false, defaultValue: "false"),
            ],
            required: ["id"]
        )
    }
}
