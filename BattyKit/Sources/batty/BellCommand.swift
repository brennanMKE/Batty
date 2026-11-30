// BellCommand.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation

/// `batty bell` (#0704): reads the Bell Feed, marks rows read, or visits the
/// newest unread row.
struct BellNounCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bell",
        abstract: "List, mark read or jump to Bell Feed rows.",
        subcommands: [BellListCommand.self, BellClearCommand.self, BellJumpCommand.self]
    )
}

/// Prints a JSON value the way every `--json` verb does.
nonisolated func printBellJSON<T: Encodable>(_ value: T, what: String) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else {
        fputs("batty: failed to encode \(what) as JSON\n", stderr)
        throw ExitCode.failure
    }
    print(text)
}

/// Returns the reply, or maps a failed outcome to its exit code.
nonisolated func unwrapBellOutcome<T>(_ outcome: AppServiceClient.Outcome<T>) throws -> T {
    switch outcome {
    case .success(let reply):
        return reply
    case .unreachable:
        fputs("batty: app unavailable\n", stderr)
        throw ExitCode(XPCExitCode.appUnavailable)
    case .requestFailed(let message):
        fputs("batty: request failed — \(message)\n", stderr)
        throw ExitCode(XPCExitCode.requestFailed)
    case .appTerminated:
        fputs("batty: app terminated\n", stderr)
        throw ExitCode(XPCExitCode.sessionTerminated)
    }
}

nonisolated func parseBellUUID(_ raw: String, flag: String) throws -> UUID {
    guard let id = UUID(uuidString: raw) else { throw ValidationError("invalid \(flag) id: \(raw)") }
    return id
}

struct BellListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List the Bell Feed's rows, newest first.",
        discussion: """
        Lists the rows the Bell Feed shows, read and unread. Marks nothing \
        read. Lists every session's rows unless --session or --self is given \
        (no BATTY_SESSION_ID fallback). --json prints an object: entries, \
        sessionID (when filtered) and unreadOnly. An unknown session id exits 4.
        """
    )

    @Option(name: .long, help: "Only this session's rows.")
    var session: String?

    @Flag(name: .customLong("self"), help: ArgumentHelp(stringLiteral: ListCommand.selfHelp))
    var `self` = false

    @Flag(name: .long, help: "Only unread rows.")
    var unread = false

    @Flag(name: .long, help: "Emit JSON (entries, sessionID, unreadOnly) instead of plain text.")
    var json = false

    func validate() throws {
        if session != nil && self.`self` { throw ValidationError(ListCommand.bothMessage) }
    }

    /// `<id>  <local time>  unread|read  <path>  <summary ?? title>  ×N`.
    nonisolated static func plainTextLine(_ entry: BellListEntryPayload, calendar: Calendar, locale: Locale) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        style.calendar = calendar
        let time = (try? Date.ISO8601FormatStyle().parse(entry.time)).map { $0.formatted(style) } ?? entry.time
        var parts = [entry.id.uuidString, time, entry.seen ? "read" : "unread", entry.path]
        if let text = entry.summary ?? entry.title { parts.append(text) }
        var line = parts.joined(separator: "  ")
        if entry.repeatCount > 1 { line += "  ×\(entry.repeatCount)" }
        return line
    }

    nonisolated func run() throws {
        let sessionID = try listSessionFilter(session: session, isSelf: self.`self`, environment: ProcessInfo.processInfo.environment)
        let endpoint = try resolveProjectAppEndpoint()
        let reply = try unwrapBellOutcome(AppServiceClient.bellList(
            endpoint: endpoint, request: BellListRequest(sessionID: sessionID, unreadOnly: unread), timeout: 3.0))
        if json {
            try printBellJSON(reply, what: "bell list")
        } else {
            for entry in reply.entries {
                print(Self.plainTextLine(entry, calendar: .current, locale: .current))
            }
        }
    }
}

struct BellClearCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clear",
        abstract: "Mark Bell Feed rows read.",
        discussion: """
        Marks the unread rows of a session, a tab, or every row read, like \
        Mark All Read. Rows stay in the Feed and focus doesn't move. With no \
        target it uses the calling session (BATTY_SESSION_ID). An unknown id \
        exits 4.
        """
    )

    static let moreThanOneTargetMessage = "specify only one of --session, --tab or --all"
    static let noTargetOutsideBattyMessage = "run inside a Batty Pane or pass --session, --tab or --all"

    @Option(name: .long, help: "Session id whose rows to mark read. Defaults to BATTY_SESSION_ID.")
    var session: String?

    @Option(name: .long, help: "Tab id whose rows to mark read.")
    var tab: String?

    @Flag(name: .long, help: "Mark every row read, including Batty's own.")
    var all = false

    @Flag(name: .long, help: "Emit JSON instead of plain text.")
    var json = false

    func validate() throws {
        guard [session != nil, tab != nil, all].filter({ $0 }).count <= 1 else {
            throw ValidationError(Self.moreThanOneTargetMessage)
        }
    }

    nonisolated static func resolveTarget(session: String?, tab: String?, all: Bool, environment: [String: String]) throws -> BellClearTarget {
        guard [session != nil, tab != nil, all].filter({ $0 }).count <= 1 else {
            throw ValidationError(moreThanOneTargetMessage)
        }
        if all { return .all }
        if let tab { return .tab(try parseBellUUID(tab, flag: "--tab")) }
        if let session { return .session(try parseBellUUID(session, flag: "--session")) }
        guard case .success(let id?) = BattyTargetResolver.resolve(flag: nil, environmentKey: .sessionID, environment: environment) else {
            throw ValidationError(noTargetOutsideBattyMessage)
        }
        return .session(id)
    }

    nonisolated func run() throws {
        let target = try Self.resolveTarget(session: session, tab: tab, all: all, environment: ProcessInfo.processInfo.environment)
        let endpoint = try resolveProjectAppEndpoint()
        let reply = try unwrapBellOutcome(AppServiceClient.bellClear(endpoint: endpoint, request: BellClearRequest(target: target), timeout: 3.0))
        if json { try printBellJSON(reply, what: "bell clear") }
    }
}

struct BellJumpCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "jump",
        abstract: "Go to the newest unread Bell Feed row.",
        discussion: """
        Does what clicking the row does: brings Batty forward on its session, \
        pane and tab, and marks it read. Repeated calls walk unread rows newest \
        to oldest. With nothing unread it prints nothing and exits 0.
        """
    )

    @Flag(name: .long, help: "Emit JSON instead of plain text.")
    var json = false

    /// The visited row's id, or nil when nothing was unread.
    nonisolated static func plainText(_ reply: BellJumpReply) -> String? {
        guard reply.jumped else { return nil }
        return reply.id?.uuidString
    }

    nonisolated func run() throws {
        let endpoint = try resolveProjectAppEndpoint()
        let reply = try unwrapBellOutcome(AppServiceClient.bellJump(endpoint: endpoint, timeout: 3.0))
        if json {
            try printBellJSON(reply, what: "bell jump")
        } else if let text = Self.plainText(reply) {
            print(text)
        }
    }
}

extension BellListCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Lists every Session's rows unless session or self is given; the reply echoes sessionID and unreadOnly, so an empty entries list is never the wrong Session. repeatCount is the row's total bells: 1 when it rang once." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(
            properties: [
                "session": CapabilitiesPropertyPayload(cliKind: .option, names: ["--session"], type: "string", description: "Only this session's rows.", required: false),
                "self": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--self"], type: "boolean", description: ListCommand.selfHelp, required: false, defaultValue: "false"),
                "unread": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--unread"], type: "boolean", description: "Only unread rows.", required: false, defaultValue: "false"),
                "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON (entries, sessionID, unreadOnly) instead of plain text.", required: false, defaultValue: "false"),
            ],
            conflicts: [
                .mutuallyExclusive(["session", "self"], description: ListCommand.bothMessage),
            ]
        )
    }
}

extension BellClearCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Rows stay in the Feed and focus doesn't move. With no target, the calling Session. The reply names the target it marked: sessionID, tabID or all." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(
            properties: [
                "session": CapabilitiesPropertyPayload(cliKind: .option, names: ["--session"], type: "string", description: "Session id whose rows to mark read. Defaults to BATTY_SESSION_ID.", required: false),
                "tab": CapabilitiesPropertyPayload(cliKind: .option, names: ["--tab"], type: "string", description: "Tab id whose rows to mark read.", required: false),
                "all": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--all"], type: "boolean", description: "Mark every row read, including Batty's own.", required: false, defaultValue: "false"),
                "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON instead of plain text.", required: false, defaultValue: "false"),
            ],
            conflicts: [
                .mutuallyExclusive(["session", "tab", "all"], description: moreThanOneTargetMessage),
            ]
        )
    }
}

extension BellJumpCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Brings Batty forward on the row's Session, Pane and Tab and marks it read; repeated calls walk older unread rows. Nothing unread: nothing happens." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(
            properties: [
                "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON instead of plain text.", required: false, defaultValue: "false"),
            ]
        )
    }
}
