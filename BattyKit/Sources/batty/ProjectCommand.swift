// ProjectCommand.swift

import ArgumentParser
import BattyXPCCore
import Foundation

/// `batty project` — the fifth noun. The CLI never reads
/// `projects.json`; the app owns `ProjectStore` and answers every verb over
/// XPC. `create` and `edit` exist so an agent can save a setup for the user
/// (user request, 2026-11-19); there is deliberately no `delete` verb.
struct ProjectNounCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "project",
        abstract: "List, open, create or edit saved Projects.",
        subcommands: [ProjectListCommand.self, ProjectOpenCommand.self, ProjectCreateCommand.self, ProjectEditCommand.self]
    )
}

nonisolated func resolveProjectAppEndpoint(
    connect: () -> Swift.Result<NSXPCListenerEndpoint, AppConnectDance.Failure> = { AppConnectDance.resolveEndpoint() }
) throws -> NSXPCListenerEndpoint {
    switch connect() {
    case .failure(.brokerUnreachable):
        fputs("batty: broker unreachable\n", stderr)
        throw ExitCode(XPCExitCode.brokerUnreachable)
    case .failure(.appUnavailable):
        fputs("batty: app unavailable\n", stderr)
        throw ExitCode(XPCExitCode.appUnavailable)
    case .failure(.appRunningUnregistered):
        fputs("batty: Batty is running but isn't responding to the broker — try relaunching it\n", stderr)
        throw ExitCode(XPCExitCode.appRunningUnregistered)
    case .failure(.appBundleUnresolved(let message)):
        fputs("batty: \(message)\n", stderr)
        throw ExitCode(XPCExitCode.appBundleUnresolved)
    case .success(let endpoint):
        return endpoint
    }
}

private nonisolated func printJSON<T: Encodable>(_ value: T, what: String) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else {
        fputs("batty: failed to encode \(what) as JSON\n", stderr)
        throw ExitCode.failure
    }
    print(text)
}

/// `batty project list` — saved Projects in the order the app lists them,
/// each with its root, Pane count and an `open` marker while a Session from
/// it is open.
struct ProjectListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List the saved Projects.",
        discussion: """
        Prints each Project's name, root folder (the home folder shown as \
        `~`), Pane count, and `open` when a Session from it is open, in the \
        order Batty lists them: most recently opened first, then Projects never \
        opened in the order saved. Projects with an open Session are listed last. \
        Read-only. `--json` adds each Project's `look`: color/colorHex, \
        symbol/symbolName, themeDark/themeLight, background (id and digest as \
        `batty background list` shows them, name, opacity and terminalOpacity \
        in percent), tabCount, startupCommandCount and runStartupCommandsOnOpen. \
        Use it to check a save.
        """
    )

    @Flag(name: .long, help: "Emit JSON instead of a plain-text table. Root paths stay absolute; one is empty for a Project with no folder on this Mac.")
    var json = false

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    nonisolated func run() throws {
        let endpoint = try resolveProjectAppEndpoint()
        switch AppServiceClient.projectList(endpoint: endpoint, timeout: 3.0) {
        case .success(let reply):
            if json {
                try printJSON(reply, what: "project list")
            } else {
                print(Self.table(reply.projects, home: NSHomeDirectory()))
            }
        case let failed:
            try failed.fail()
        }
    }

    static func abbreviatingHome(_ path: String, home: String) -> String {
        guard !home.isEmpty, home != "/" else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// The folder on this Mac, or for a Project that names none the server's.
    static func folder(of entry: ProjectListEntry, home: String) -> String {
        if entry.rootPath.isEmpty, let remote = entry.remote { return "\(remote.server):\(remote.rootPath)" }
        return abbreviatingHome(entry.rootPath, home: home)
    }

    static func table(_ entries: [ProjectListEntry], home: String) -> String {
        guard !entries.isEmpty else { return "No saved Projects." }
        let rows = entries.map { ($0.name, folder(of: $0, home: home), String($0.paneCount), $0.isOpen) }
        let nameWidth = max("NAME".count, rows.map(\.0.count).max() ?? 0) + 2
        let rootWidth = max("ROOT".count, rows.map(\.1.count).max() ?? 0) + 2
        func pad(_ text: String, _ width: Int) -> String {
            text + String(repeating: " ", count: max(0, width - text.count))
        }
        var lines = [pad("NAME", nameWidth) + pad("ROOT", rootWidth) + "PANES"]
        for (name, root, panes, isOpen) in rows {
            lines.append(pad(name, nameWidth) + pad(root, rootWidth) + panes + (isOpen ? "  open" : ""))
        }
        return lines.joined(separator: "\n")
    }
}

extension ProjectListCommand: RemoteTargetCommand {}

extension ProjectListCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON instead of a plain-text table. Root paths stay absolute; one is empty for a Project with no folder on this Mac.", required: false, defaultValue: "false"),
        ])
    }

    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        capabilitiesInputSchema.addingRemoteTarget(flags: flags)
    }
}

/// `batty project open <name>` — opens a saved Project as a Session, or
/// focuses its Session when one is already open. **Activating**, like the
/// `focus` verbs, and not destructive.
///
/// **Startup commands are never run without the user's consent, and this
/// verb has no way to skip the prompt.** When the Project's commands are new
/// or have changed, Batty shows its approval sheet and no Session exists
/// until the user answers; the reply is held until then. If the sheet goes
/// unanswered for `ProjectOpenRequest.confirmationBoundSeconds` Batty
/// withdraws it, opens nothing, and this command exits
/// `XPCExitCode.awaitingConfirmation` (8). A sheet the user dismisses is an
/// ordinary failed request (exit 4).
struct ProjectOpenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "open",
        abstract: "Open a saved Project as a Session, or focus its Session if one is open.",
        discussion: helpDiscussion(flags: .current)
    )

    nonisolated static func helpDiscussion(flags: FeatureFlags) -> String {
        """
        <name> matches a saved Project's name case-insensitively, exactly. \
        Prints `Opened Session "<name>"`, or `Focused Session "<name>"` when \
        a Session from the Project was already open; --new \(flags.projectRuns ? "opens" : "always opens") \
        another copy. An unknown name exits 4 and lists the close matches.

        If the Project has startup commands Batty has not seen before, or \
        they changed, Batty asks the user to approve them first and this \
        command waits for the answer (there is no option to skip the \
        prompt). If nobody answers within \(ProjectOpenRequest.confirmationBoundSeconds) \
        seconds Batty withdraws the prompt, nothing is opened, and the exit \
        status is 8. Answer the prompt in Batty and run the command again.
        """ + (flags.projectRuns ? "\n\n" + runningProjectsText : "")
    }

    /// Only where `FeatureFlags.projectRuns` is on: `--help` of the released
    /// `batty` must not describe it.
    nonisolated static let runningProjectsText = """
        A Project that opens on a server with Belfry 0.4.0 or later can \
        already run there. Then Batty shows what runs, runs no startup \
        command and asks about none; the reply says that it was already \
        running ("attached": true with --json), and --new focuses the \
        Project's open Session, since two would show the same terminals. If \
        the server restarted since, the Tabs that it had come back, with the \
        commands that they had; a Project that was changed since starts as it \
        is saved instead, and the note says so. Otherwise the server starts \
        every Tab, once. What didn't start or can only be watched is said on \
        standard error ("note" with --json). If the message says that the \
        Project may have started, run the command again once the server \
        answers.
        """

    nonisolated static func newHelp(flags: FeatureFlags) -> String {
        "Open another Session even if one from this Project is already open\(flags.projectRuns ? ", unless it runs on a server" : "")."
    }

    nonisolated static func jsonHelp(flags: FeatureFlags) -> String {
        "Emit JSON (sessionID, paneID, created, name\(flags.projectRuns ? ", on a server also attached, note" : "")) instead of a sentence."
    }

    @Argument(help: "Name of the saved Project (case-insensitive).")
    var name: String

    @Flag(name: .long, help: ArgumentHelp(Self.newHelp(flags: .current)))
    var new = false

    @Flag(name: .long, help: ArgumentHelp(Self.jsonHelp(flags: .current)))
    var json = false

    /// #0930. Listed only where `batty remote` is.
    @Option(name: .long, help: ArgumentHelp(Self.serverDescription, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var server: String?

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    nonisolated static let serverDescription = "Open on this paired server (short name) this time only; the Project isn't changed."

    nonisolated func validate() throws {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("the Project name must not be empty")
        }
        if let server, server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--server needs a server's short name")
        }
    }

    nonisolated func run() throws {
        if let message = Self.serverRefusal(server: server, flags: .current) {
            fputs("batty: \(message)\n", stderr)
            throw ExitCode.failure
        }
        let endpoint = try resolveProjectAppEndpoint()
        let timeout = TimeInterval(ProjectOpenRequest.confirmationBoundSeconds + 10)
        let server = server?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch AppServiceClient.projectOpen(endpoint: endpoint, name: name, openNew: new, server: server, timeout: timeout) {
        case .success(let reply):
            switch reply.status {
            case .opened:
                if let message = Self.ignoredServerError(server: server, reply: reply) {
                    fputs("batty: \(message)\n", stderr)
                    throw ExitCode.failure
                }
                if json {
                    try printJSON(OpenedJSON(reply), what: "opened Project")
                } else {
                    print(Self.sentence(for: reply))
                    if let note = reply.note { fputs("batty: \(note)\n", stderr) }
                }
            case .awaitingConfirmation:
                fputs("batty: Batty is waiting for you to approve the startup commands for \"\(reply.name)\"; the prompt went unanswered and was withdrawn, so nothing was opened. Answer it in Batty next time, or run the command again\n", stderr)
                throw ExitCode(XPCExitCode.awaitingConfirmation)
            }
        case let failed:
            try failed.fail()
        }
    }

    static func sentence(for reply: ProjectOpenReply) -> String {
        let verb = reply.created ? "Opened" : "Focused"
        if reply.attached == true {
            return "\(verb) Session \"\(reply.name)\"\(reply.server.map { " on \($0)" } ?? ""); it was already running, so nothing was started"
        }
        if reply.onThisMac == true { return "\(verb) Session \"\(reply.name)\" on this Mac" }
        return reply.server.map { "\(verb) Session \"\(reply.name)\" on \($0)" } ?? "\(verb) Session \"\(reply.name)\""
    }

    /// Why `--server` is refused before any XPC call (exit 1), or nil.
    nonisolated static func serverRefusal(server: String?, flags: FeatureFlags) -> String? {
        server == nil ? nil : ProjectWriteOptions.remoteOptionsError(used: ["--server"], flags: flags)
    }

    /// An app older than `server` opens the Project on this Mac and answers
    /// without it, or without `onThisMac`.
    nonisolated static func ignoredServerError(server: String?, reply: ProjectOpenReply) -> String? {
        guard server != nil, reply.server == nil, reply.onThisMac != true else { return nil }
        return "this Batty ignored --server and opened the Project on this Mac; update Batty"
    }

    struct OpenedJSON: Encodable, Equatable {
        let name: String
        let sessionID: UUID?
        let paneID: UUID?
        let created: Bool
        let server: String?
        let onThisMac: Bool?
        let attached: Bool?
        let note: String?

        init(_ reply: ProjectOpenReply) {
            name = reply.name
            sessionID = reply.sessionID
            paneID = reply.paneID
            created = reply.created
            server = reply.server
            onThisMac = reply.onThisMac
            attached = reply.attached
            note = reply.note
        }
    }
}

extension ProjectOpenCommand: RemoteTargetCommand {}

extension ProjectOpenCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "New or changed startup commands need the user's approval in Batty; unanswered within \(ProjectOpenRequest.confirmationBoundSeconds) seconds, nothing opens (exit 8)." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload { baseInputSchema(flags: .current) }

    private nonisolated static func baseInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "name": CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: "Name of the saved Project (case-insensitive).", required: true),
            "new": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--new"], type: "boolean", description: newHelp(flags: flags), required: false, defaultValue: "false"),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: jsonHelp(flags: flags), required: false, defaultValue: "false"),
        ], required: ["name"])
    }

    /// Adds `server` only where `batty remote` is listed (#0930).
    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        let base = baseInputSchema(flags: flags)
        guard flags.listsRemoteCLI else { return base }
        var properties = base.properties
        properties["server"] = CapabilitiesPropertyPayload(cliKind: .option, names: ["--server"], type: "string", description: serverDescription, required: false)
        return CapabilitiesInputSchemaPayload(properties: properties, required: base.required, conflicts: base.conflicts)
            .addingRemoteTarget(flags: flags)
    }
}
