// ServerCommand.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation

/// `batty server` — the sixth noun (#0648). `start` needs a trailing
/// command and a working directory, and `stop`/`restart` act on a running
/// process rather than a Pane, so none of this fits `pane split`
/// (`docs/batty-cli-design.md` §1.1). Beta only until 1.5.0.
struct ServerNounCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "server",
        abstract: "Start, share, serve, list, stop, restart, unshare, share on the tailnet or wait for a dev server listed in the toolbar's Servers.",
        subcommands: [ServerStartCommand.self, ServerShareCommand.self, ServerServeCommand.self, ServerListCommand.self, ServerStopCommand.self, ServerRestartCommand.self, ServerUnshareCommand.self, ServerTailnetCommand.self, ServerWaitCommand.self]
    )
}

private nonisolated func resolveServerEndpoint() throws -> NSXPCListenerEndpoint {
    switch AppConnectDance.resolveEndpoint() {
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

private nonisolated func resolveCallingPaneID(flag: String?) throws -> UUID? {
    switch BattyTargetResolver.resolve(flag: flag, environmentKey: .paneID) {
    case let .success(id):
        return id
    case let .failure(.malformedFlag(raw)):
        fputs("batty: invalid --pane id: \(raw)\n", stderr)
        throw ExitCode.failure
    }
}

private nonisolated func failOutcome<T>(_ outcome: AppServiceClient.Outcome<T>) throws -> T {
    switch outcome {
    case .success(let value):
        return value
    case let failed:
        try failed.fail()
    }
}

private nonisolated func printJSON(_ value: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else {
        fputs("batty: failed to encode server reply as JSON\n", stderr)
        throw ExitCode.failure
    }
    print(text)
}

/// Sends a `server` verb and prints the reply: the server id, or
/// `ServerReply` as JSON.
private nonisolated func sendServer(verb: String, request: some Encodable, json: Bool, timeout: TimeInterval) throws -> ServerReply {
    let endpoint = try resolveServerEndpoint()
    let reply = try failOutcome(AppServiceClient.server(verb: verb, request: request, endpoint: endpoint, timeout: timeout))
    if json {
        try printJSON(reply)
    } else {
        print(reply.serverID.uuidString)
        if let tailnet = reply.tailnetURL { print(tailnet) }
    }
    for note in ServerPortFacts(reply).notes { fputs("batty: \(note)\n", stderr) }
    if let error = reply.tailnetError {
        fputs("batty: tailnet: \(error)\n", stderr)
        throw ExitCode(XPCExitCode.requestFailed)
    }
    return reply
}

/// Sends a waitable `server` verb; after the reply prints, exits by its
/// `waitResult` (#0756).
private nonisolated func sendWaitedServer(verb: String, request: some Encodable, json: Bool, timeout: TimeInterval, wait: Bool, waitSeconds: Double, result: (ServerReply) -> ServerWaitResult? = { $0.waitResult }) throws {
    let reply = try sendServer(verb: verb, request: request, json: json, timeout: timeout)
    guard wait else { return }
    let (status, message) = ServerWaitCLI.exit(for: result(reply), exitCode: reply.exitCode, timeout: waitSeconds, waited: true, facts: ServerPortFacts(reply))
    if let message { fputs("batty: \(message)\n", stderr) }
    if status != 0 { throw ExitCode(status) }
}

/// What a reply says about the server's port, for the messages on stderr.
/// Every value is nil from an older Batty.
nonisolated struct ServerPortFacts {
    var port: Int?
    var pid: Int32?
    var state: ServerState?
    var source: ServerListenerSource?
    var holder: ServerPortHolder?
    var otherPorts: [Int]?
    var isCommandPending = false

    init(port: Int? = nil, pid: Int32? = nil, state: ServerState? = nil, source: ServerListenerSource? = nil, holder: ServerPortHolder? = nil, otherPorts: [Int]? = nil, isCommandPending: Bool = false) {
        self.port = port
        self.pid = pid
        self.state = state
        self.source = source
        self.holder = holder
        self.otherPorts = otherPorts
        self.isCommandPending = isCommandPending
    }

    init(_ reply: ServerReply) {
        self.init(port: reply.port, pid: reply.pid, state: reply.state, source: reply.listenerSource, holder: reply.portHolder, otherPorts: reply.otherPorts, isCommandPending: reply.commandPending == true)
    }

    init(_ item: ServerListItem) {
        self.init(port: item.port, pid: item.pid, state: item.state, source: item.listenerSource, holder: item.portHolder, otherPorts: item.otherPorts, isCommandPending: item.commandPending == true)
    }

    /// For a reply that succeeded.
    var notes: [String] {
        guard let port else { return [] }
        if state == .stopped, let holder { return ["port \(port) is still in use by \(holder.name) (pid \(holder.pid))"] }
        guard state == .listening else { return [] }
        let process = pid.map { "pid \($0)" } ?? "a process"
        switch source {
        case .other: return ["port \(port) is held by \(process), which this server's terminal didn't start (as with Docker)"]
        case .unknown: return ["port \(port) is held by \(process); Batty can't tell whether this server started it"]
        case .terminal, nil: return []
        }
    }

    /// Why a wait ran to its end.
    var timeoutReason: String? {
        if isCommandPending { return "its terminal's shell isn't ready, so the command hasn't been typed" }
        if let port, let other = otherPorts?.first {
            return "nothing of this server listens on port \(port), but its command listens on \(otherPorts?.map(String.init).joined(separator: ", ") ?? ""); stop it and start it with --port \(other)"
        }
        if let port, let holder { return "port \(port) is held by \(holder.name) (pid \(holder.pid)), which isn't this server" }
        return nil
    }
}

/// How a waited server verb exits (#0756, #0753 D1): 0 listening; 9 the
/// command exited non-zero before listening; 10 any other ending; 4 when
/// the app replied without waiting (an older Batty), except a start reply
/// that is listening (`startWaitResult`).
nonisolated enum ServerWaitCLI {
    static func exit(for result: ServerWaitResult?, exitCode: Int?, timeout: Double, waited: Bool, facts: ServerPortFacts = ServerPortFacts()) -> (status: Int32, message: String?) {
        guard waited else { return (0, nil) }
        switch result {
        case nil:
            return (XPCExitCode.requestFailed, "this Batty app didn't wait; update Batty")
        case .listening?:
            return (0, nil)
        case .exited?:
            if let exitCode, exitCode != 0 {
                return (XPCExitCode.commandFailed, "server exited \(exitCode) before listening")
            }
            return (XPCExitCode.waitIncomplete, "server exited " + (exitCode.map(String.init) ?? "with an unknown status") + " before listening")
        case .stopped?:
            return (XPCExitCode.waitIncomplete, "server stopped before listening")
        case .timedOut?:
            let seconds = timeout.rounded() == timeout ? String(Int(timeout)) : String(timeout)
            return (XPCExitCode.waitIncomplete, "still starting after \(seconds) seconds; " + (facts.timeoutReason ?? "the server keeps running"))
        }
    }

    static func validate(wait: Bool, timeout: Double?) throws {
        guard let timeout else { return }
        guard wait else { throw ValidationError("--timeout requires --wait") }
        if let error = WaitTimeout.validationError(timeout) { throw ValidationError("--timeout \(error)") }
    }

    /// An older app sent no `waitResult` when start's wait succeeded (#0768).
    static func startWaitResult(_ reply: ServerReply) -> ServerWaitResult? {
        reply.waitResult ?? (reply.state == .listening ? .listening : nil)
    }

    static let discussion = "--wait waits until the server listens (exit 0), its command exits non-zero first (exit 9), or it stops, exits 0 or is still starting at --timeout (exit 10); the --json reply's waitResult (listening, exited, stopped, timedOut) says which, and is printed in every case."
}

/// `tailscale serve` may run an HTTPS-certificate flow; the app bounds each
/// call at 20 s.
private nonisolated let tailnetTimeout: TimeInterval = 60

/// Generous enough for a Stop that escalates all the way to SIGKILL,
/// including PhotonHTTP's drain of up to 10 s after the first signal.
private nonisolated let serverStopTimeout: TimeInterval = 20

private nonisolated let remoteOpenHelp = "Only in a remote terminal: share the server on your tailnet while it runs, and open its page in the browser of the Mac showing the terminal."
private nonisolated let remoteTailnetHelp = "Only in a remote terminal: share the server on your tailnet while it runs, and print the page's address."

/// These share for as long as the server's terminal runs, which only a remote terminal's server does.
private nonisolated func refuseRemoteOnly(_ flags: [(isOn: Bool, name: String)], port: Int?) throws {
    guard let flag = flags.first(where: \.isOn) else { return }
    fputs("batty: \(flag.name) is only for a server that a remote terminal runs itself, not for one of Batty on this Mac. Use `\(ServiceNames.current.cliCommandName) server tailnet --port \(port.map(String.init) ?? "<port>")` once it runs.\n", stderr)
    throw ExitCode.failure
}

private nonisolated func validatePort(_ port: Int) throws {
    guard (1...65535).contains(port) else { throw ValidationError("--port must be between 1 and 65535") }
}

struct ServerStartCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "start",
        abstract: "Run a dev server in a terminal Pane and list it in the toolbar's Servers, printing the server's id.",
        discussion: """
        Example: batty server start --port 8083 -- go run .

        The command runs in a new terminal Pane split from the calling Pane, in this \
        command's working directory or --cwd; the keyboard stays in the calling Pane. One argument after \
        `--` is used verbatim as shell text; several are quoted and joined. \
        Running it again for the same port reuses that server and its \
        terminal, replaces the command and restarts. A port that another \
        program holds is refused, and named, before anything starts. Once the port listens, a \
        Process Status Pane on the listener opens below the terminal Pane \
        (--no-process-view skips it); until then a --json reply has \
        processPanePending: true instead of processPaneID. --name also \
        titles the server's terminal Tab, unless you renamed the Tab. \
        \(ServerWaitCLI.discussion)
        """
    )

    @Option(name: .long, help: "TCP port the server listens on (1-65535).")
    var port: Int

    @Option(name: .long, help: "URL to copy and probe. Defaults to http://127.0.0.1:<port>/.")
    var url: String?

    @Option(name: .long, help: "Name shown in the Servers list and on the terminal Tab.")
    var name: String?

    @Option(name: .long, help: "Where the terminal Pane goes: right (default) or down.")
    var split: ServerSplit?

    @Option(name: .long, help: "Pane the terminal Pane is split from. Falls back to BATTY_PANE_ID, then the focused pane.")
    var pane: String?

    @Option(name: .long, help: "Directory the command runs in, absolute or relative to this one. Defaults to this command's working directory. Must be an existing directory.")
    var cwd: String?

    @Flag(name: .long, help: "Don't open a Process Status Pane on the server's process.")
    var noProcessView = false

    @Flag(name: .long, help: ArgumentHelp(stringLiteral: remoteOpenHelp))
    var open = false

    @Flag(name: .long, help: ArgumentHelp(stringLiteral: remoteTailnetHelp))
    var tailnet = false

    @Flag(name: .long, help: waitHelp)
    var wait = false

    @Option(name: .long, help: "Seconds --wait waits, at most 86400. Defaults to 60.")
    var timeout: Double = 60

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    @Flag(name: .long, help: "Emit JSON (serverID, name, kind, terminalPaneID, terminalTabID, processPaneID or processPanePending, url, pid, state) instead of the id.")
    var json = false

    @Argument(parsing: .postTerminator, help: "The server command, after --.")
    var command: [String] = []

    nonisolated func validate() throws {
        try validatePort(port)
        guard !command.isEmpty else { throw ValidationError("give the server command after --, for example: -- go run .") }
        if EmptyArgument.isBlank(command.joined()) { throw ValidationError("the command after -- is empty. Give one, for example: -- go run . (is a shell variable unset?)") }
        try refuseEmpty([(cwd, "--cwd")])
        if let error = WaitTimeout.validationError(timeout) { throw ValidationError("--timeout \(error)") }
    }

    nonisolated func request(currentDirectory: String = FileManager.default.currentDirectoryPath) throws -> ServerStartRequest {
        let workingDirectory: String
        if let cwd {
            switch WorkingDirectoryArgument.resolve(cwd, currentDirectory: currentDirectory) {
            case .success(let resolved):
                workingDirectory = resolved
            case let .failure(error):
                fputs("batty: \(error.message)\n", stderr)
                throw ExitCode.failure
            }
        } else {
            workingDirectory = URL(fileURLWithPath: currentDirectory).standardizedFileURL.path
        }
        return ServerStartRequest(
            paneID: try resolveCallingPaneID(flag: pane), port: port, command: ShellCommandJoiner.join(command),
            workingDirectory: workingDirectory,
            url: url, name: name, split: split, processView: noProcessView ? false : nil, wait: wait ? true : nil, waitTimeoutSeconds: wait ? timeout : nil
        )
    }

    nonisolated func run() throws {
        try refuseRemoteOnly([(open, "--open"), (tailnet, "--tailnet")], port: port)
        try sendWaitedServer(verb: XPCVerb.serverStart, request: try request(), json: json, timeout: (wait ? timeout : 0) + serverStopTimeout, wait: wait, waitSeconds: timeout, result: ServerWaitCLI.startWaitResult)
    }
}

extension ServerSplit: ExpressibleByArgument {}
extension ServeEngine: ExpressibleByArgument {}

struct ServerShareCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "share",
        abstract: "List a server already listening on 127.0.0.1 in the toolbar's Servers and watch its process, printing the server's id.",
        discussion: """
        Example: batty server share --port 8083

        Fails when nothing of yours listens on the port. Opens a Process \
        Status Pane on the listening process beside the calling Pane \
        (--no-process-view skips it); the keyboard stays in the calling \
        Pane. Batty never stops or restarts a shared server: stop it \
        yourself, and use batty server unshare to remove it from the list. \
        Running share again for the same port returns the same server and \
        reuses its Process Status Pane. --tailnet also runs batty server \
        tailnet; if that step fails the share stands and the command exits \
        nonzero. \(ServerWaitCLI.discussion)
        """
    )

    @Option(name: .long, help: "TCP port the server listens on (1-65535).")
    var port: Int

    @Option(name: .long, help: "Name shown in the Servers list.")
    var name: String?

    @Option(name: .long, help: "URL to copy and probe. Defaults to http://127.0.0.1:<port>/.")
    var url: String?

    @Option(name: .long, help: "Where the Process Status Pane goes: right (default) or down.")
    var split: ServerSplit?

    @Option(name: .long, help: "Pane the Process Status Pane is split from. Falls back to BATTY_PANE_ID, then the focused pane.")
    var pane: String?

    @Flag(name: .long, help: "Don't open a Process Status Pane on the server's process.")
    var noProcessView = false

    @Flag(name: .long, help: "Also share the server on your tailnet with tailscale serve.")
    var tailnet = false

    @Flag(name: .long, help: waitHelp)
    var wait = false

    @Option(name: .long, help: "Seconds --wait waits, at most 86400. Defaults to 60.")
    var timeout: Double?

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    @Flag(name: .long, help: "Emit JSON (serverID, name, kind, processPaneID, url, tailnetURL, pid, state) instead of the id.")
    var json = false

    nonisolated func validate() throws {
        try validatePort(port)
        try ServerWaitCLI.validate(wait: wait, timeout: timeout)
    }

    nonisolated func request() throws -> ServerShareRequest {
        ServerShareRequest(
            paneID: try resolveCallingPaneID(flag: pane), port: port, url: url, name: name,
            split: split, processView: noProcessView ? false : nil, tailnet: tailnet ? true : nil,
            wait: wait ? true : nil, waitTimeoutSeconds: wait ? (timeout ?? 60) : nil
        )
    }

    nonisolated func run() throws {
        let base = tailnet ? tailnetTimeout : serverStopTimeout
        try sendWaitedServer(verb: XPCVerb.serverShare, request: try request(), json: json, timeout: (wait ? timeout ?? 60 : 0) + base, wait: wait, waitSeconds: timeout ?? 60)
    }
}

struct ServerListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List the servers in the toolbar's Servers with each one's id, name, port, kind (terminal, external, static or photon), state and url.",
        discussion: """
        This is how another Session or agent finds a server. --json items \
        also carry sessionID, command, cwd, root, startedAt, pid, \
        terminalPaneID, terminalTabID and processPaneID, and listenerSource, \
        portHolder, otherPorts and commandPending when they apply; cwd and root use the /tmp \
        spelling, not /private/tmp. --name keeps only the servers with \
        exactly that name. Lists every server unless --session or --self is \
        given (no BATTY_SESSION_ID fallback). A stopped server leaves the list.
        """
    )

    @Option(name: .long, help: "Only the servers with exactly this name.")
    var name: String?

    @Option(name: .long, help: "Only the servers in this session.")
    var session: String?

    @Flag(name: .customLong("self"), help: ArgumentHelp(stringLiteral: ListCommand.selfHelp))
    var `self` = false

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    @Flag(name: .long, help: "Emit JSON ({ servers: [...] }) instead of lines.")
    var json = false

    func validate() throws {
        if session != nil && self.`self` { throw ValidationError(ListCommand.bothMessage) }
    }

    nonisolated static func filtered(_ reply: ServerListReply, name: String?, sessionID: UUID? = nil) -> ServerListReply {
        guard name != nil || sessionID != nil else { return reply }
        return ServerListReply(servers: reply.servers.filter { item in
            (name == nil || item.name == name) && (sessionID == nil || item.sessionID == sessionID)
        })
    }

    nonisolated static func lines(_ reply: ServerListReply) -> [String] {
        reply.servers.map { item in
            var fields = [item.serverID.uuidString, item.name, String(item.port), item.kind.rawValue, item.state.rawValue, item.url]
            if let tailnet = item.tailnetURL { fields.append(tailnet) }
            return fields.joined(separator: "\t")
        }
    }

    nonisolated func run() throws {
        let sessionID = try listSessionFilter(session: session, isSelf: self.`self`, environment: ProcessInfo.processInfo.environment)
        let endpoint = try resolveServerEndpoint()
        let reply = Self.filtered(try failOutcome(AppServiceClient.serverList(endpoint: endpoint, timeout: serverStopTimeout)), name: name, sessionID: sessionID)
        if json {
            try printJSON(reply)
        } else {
            for line in Self.lines(reply) { print(line) }
        }
    }
}

struct ServerServeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "serve",
        abstract: "Serve a folder on 127.0.0.1, printing the server's id.",
        discussion: """
        Example: batty server serve ./site --open

        When PhotonHTTP's photon command is installed, serve runs \
        photon serve in a new terminal Pane; otherwise Batty's built-in \
        server serves the folder. --engine picks one explicitly; \
        --engine photon fails when photon isn't installed. The built-in \
        server reloads open pages when a file under the folder changes \
        (--no-inject turns that off); photon doesn't. Both bind 127.0.0.1 \
        only. photon opens a Process Status Pane once it listens \
        (--no-process-view skips it); until then a --json reply has \
        processPanePending: true. Running serve again on the same folder \
        reuses its server. batty server stop stops it. \(ServerWaitCLI.discussion)
        """
    )

    @Argument(help: "Folder to serve. Defaults to this directory.")
    var dir: String?

    @Option(name: .long, help: "Port to listen on (1-65535). Defaults to a free port.")
    var port: Int?

    @Flag(name: .long, help: "Also open the site in the default browser; only when the user is watching.")
    var open = false

    @Flag(name: .long, help: ArgumentHelp(stringLiteral: remoteTailnetHelp))
    var tailnet = false

    @Flag(name: .long, help: "Built-in server only: serve files byte-for-byte, with no live-reload script in HTML.")
    var noInject = false

    @Option(name: .long, help: "builtin or photon. Defaults to photon when PhotonHTTP's photon is installed, else builtin.")
    var engine: ServeEngine?

    @Option(name: .long, help: "photon only: where its terminal Pane goes: right or down. Defaults to right.")
    var split: ServerSplit?

    @Option(name: .long, help: "photon only: Pane id to split from (defaults to $BATTY_PANE_ID, then the focused Pane).")
    var pane: String?

    @Flag(name: .long, help: "photon only: don't open a Process Status Pane on the server's process.")
    var noProcessView = false

    @Flag(name: .long, help: waitHelp)
    var wait = false

    @Option(name: .long, help: "Seconds --wait waits, at most 86400. Defaults to 60.")
    var timeout: Double?

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    @Flag(name: .long, help: "Emit JSON (serverID, url, root, kind, engine, terminalPaneID, terminalTabID, processPaneID or processPanePending, state) instead of the id.")
    var json = false

    nonisolated func validate() throws {
        if let port { try validatePort(port) }
        try refuseEmpty([(dir, "the folder to serve")])
        try ServerWaitCLI.validate(wait: wait, timeout: timeout)
    }

    nonisolated func request(currentDirectory: String = FileManager.default.currentDirectoryPath, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> ServerServeRequest {
        guard let root = PathArgument.absolute(dir ?? ".", currentDirectory: currentDirectory) else {
            throw ValidationError(EmptyArgument.message(dir, "the folder to serve") ?? "")
        }
        return ServerServeRequest(
            paneID: try resolveCallingPaneID(flag: pane), root: root, port: port,
            open: open ? true : nil, inject: noInject ? false : nil, split: split,
            engine: engine, searchPath: environment["PATH"], processView: noProcessView ? false : nil,
            wait: wait ? true : nil, waitTimeoutSeconds: wait ? (timeout ?? 60) : nil)
    }

    nonisolated func run() throws {
        try refuseRemoteOnly([(tailnet, "--tailnet")], port: port)
        try sendWaitedServer(verb: XPCVerb.serverServe, request: try request(), json: json, timeout: (wait ? timeout ?? 60 : 0) + serverStopTimeout, wait: wait, waitSeconds: timeout ?? 60)
    }
}

/// `stop`, `restart` and `unshare` name the server by id or by port.
/// `closeTerminal` is stop's only.
private nonisolated func controlRequest(id: String?, port: Int?, pane: String?, closeTerminal: Bool? = nil) throws -> ServerControlRequest {
    if let id {
        guard let uuid = UUID(uuidString: id) else { throw ValidationError("invalid server id: \(id)") }
        return ServerControlRequest(paneID: try resolveCallingPaneID(flag: pane), serverID: uuid, closeTerminal: closeTerminal)
    }
    guard let port else { throw ValidationError("give --port or a server id") }
    try validatePort(port)
    return ServerControlRequest(paneID: try resolveCallingPaneID(flag: pane), port: port, closeTerminal: closeTerminal)
}

struct ServerStopCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop",
        abstract: "Stop a server Batty started (SIGINT, then SIGTERM, then SIGKILL). Refused for a shared server.",
        discussion: """
        Example: batty server stop --port 8083 --close-terminal

        A successful stop closes the server's Process Status Pane, unless \
        you pointed it at another process or it is the only Pane in its \
        Session. The terminal Pane stays, with the server's last output; \
        --close-terminal also closes its terminal Tab (and the Pane when \
        that was its only Tab). The --json reply lists what closed in \
        closedPaneIDs and closedTabIDs, and removedBellCount (the closed \
        Tab's Bell Feed rows).
        """
    )

    @Argument(help: "Server id. Omit to name it by --port.")
    var id: String?

    @Option(name: .long, help: "Port of the server.")
    var port: Int?

    @Option(name: .long, help: "Accepted for compatibility; has no effect.")
    var pane: String?

    @Flag(name: .long, help: "Also close the server's terminal Tab.")
    var closeTerminal = false

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    @Flag(name: .long, help: "Emit JSON (closedPaneIDs, closedTabIDs, state, exitCode, signal, ...) instead of the id.")
    var json = false

    nonisolated func validate() throws {
        _ = try controlRequest(id: id, port: port, pane: nil)
    }

    nonisolated func request() throws -> ServerControlRequest {
        try controlRequest(id: id, port: port, pane: pane, closeTerminal: closeTerminal ? true : nil)
    }

    nonisolated func run() throws {
        _ = try sendServer(verb: XPCVerb.serverStop, request: try request(), json: json, timeout: serverStopTimeout)
    }
}

struct ServerRestartCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restart",
        abstract: "Stop a server Batty started and run its command again. Refused for a shared server.",
        discussion: ServerWaitCLI.discussion + " The --json reply's signal is how Batty's stop ended the previous process; state and pid are the new one's."
    )

    @Argument(help: "Server id. Omit to name it by --port.")
    var id: String?

    @Option(name: .long, help: "Port of the server.")
    var port: Int?

    @Option(name: .long, help: "Accepted for compatibility; has no effect.")
    var pane: String?

    @Flag(name: .long, help: waitHelp)
    var wait = false

    @Option(name: .long, help: "Seconds --wait waits, at most 86400. Defaults to 60.")
    var timeout: Double?

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    @Flag(name: .long, help: "Emit JSON (serverID, port, command, cwd, state, signal, waitResult, ...) instead of the id.")
    var json = false

    nonisolated func validate() throws {
        _ = try controlRequest(id: id, port: port, pane: nil)
        try ServerWaitCLI.validate(wait: wait, timeout: timeout)
    }

    nonisolated func request() throws -> ServerControlRequest {
        var request = try controlRequest(id: id, port: port, pane: pane)
        if wait {
            request.wait = true
            request.waitTimeoutSeconds = timeout ?? 60
        }
        return request
    }

    nonisolated func run() throws {
        try sendWaitedServer(verb: XPCVerb.serverRestart, request: try request(), json: json, timeout: (wait ? timeout ?? 60 : 0) + serverStopTimeout, wait: wait, waitSeconds: timeout ?? 60)
    }
}

private nonisolated let waitHelp: ArgumentHelp = "Wait until the server listens, exits, or --timeout passes; exits 0, 9 or 10."

struct ServerWaitCommand: ParsableCommand {
    static let missingTargetMessage = "give exactly one of a server id, --port or --name"

    static let configuration = CommandConfiguration(
        commandName: "wait",
        abstract: "Wait until a server, named by id, port or name, is listening, has ended, or --timeout passes.",
        discussion: """
        Example: batty server wait --name api --timeout 60 --json

        A --port or --name may name a server that doesn't exist yet, for \
        example one another agent is about to start; an id must exist now. \
        The name is the one batty server list shows; more than one server \
        with it is refused. The timeout covers waiting for the server to \
        appear and to listen. Exits 0 when it listens, 9 when its command \
        exited non-zero, and 10 when it stopped, exited 0 or --timeout \
        passed; the --json reply (waitResult, exitCode, and server with the \
        server list fields, absent when nothing matched) is printed in \
        every case. Plain output is serverID, state and url, tab-separated.
        """
    )

    @Argument(help: "Server id.")
    var id: String?

    @Option(name: .long, help: "Port of the server.")
    var port: Int?

    @Option(name: .long, help: "Name of the server, as server list shows it.")
    var name: String?

    @Option(name: .long, help: "Seconds to wait, at most 86400. Defaults to 60.")
    var timeout: Double = 60

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    @Flag(name: .long, help: "Emit JSON (waitResult, exitCode, server) instead of a line.")
    var json = false

    nonisolated func validate() throws {
        guard [id != nil, port != nil, name != nil].filter({ $0 }).count == 1 else {
            throw ValidationError(Self.missingTargetMessage)
        }
        if let port { try validatePort(port) }
        if let id, UUID(uuidString: id) == nil { throw ValidationError("invalid server id: \(id)") }
        if let error = WaitTimeout.validationError(timeout) { throw ValidationError("--timeout \(error)") }
    }

    nonisolated static func noMatchMessage(id: String?, port: Int?, name: String?, timeout: Double) -> String {
        let target = if let port { "port \(port)" } else if let name { "name \"\(name)\"" } else { "id \(id ?? "")" }
        var message = "no server in Batty's Servers list matched \(target) after \(Int(timeout)) seconds"
        if port != nil { message += "; batty server share adds a server Batty didn't start" }
        return message
    }

    nonisolated func request() throws -> ServerWaitRequest {
        ServerWaitRequest(serverID: id.flatMap(UUID.init(uuidString:)), port: port, name: name, waitTimeoutSeconds: timeout)
    }

    nonisolated func run() throws {
        let endpoint = try resolveServerEndpoint()
        let reply = try failOutcome(AppServiceClient.serverWait(request: try request(), endpoint: endpoint, timeout: timeout + serverStopTimeout))
        if json {
            try printJSON(reply)
        } else if let server = reply.server {
            print([server.serverID.uuidString, server.state.rawValue, server.url].joined(separator: "\t"))
        }
        let facts = reply.server.map { ServerPortFacts($0) } ?? ServerPortFacts()
        for note in facts.notes { fputs("batty: \(note)\n", stderr) }
        let (status, message) = ServerWaitCLI.exit(for: reply.waitResult, exitCode: reply.exitCode, timeout: timeout, waited: true, facts: facts)
        if let message {
            fputs("batty: \(reply.server == nil && reply.waitResult == .timedOut ? Self.noMatchMessage(id: id, port: port, name: name, timeout: timeout) : message)\n", stderr)
        }
        if status != 0 { throw ExitCode(status) }
    }
}

struct ServerUnshareCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "unshare",
        abstract: "Remove a shared server from the toolbar's Servers without signalling it. Refused for a server Batty started."
    )

    @Argument(help: "Server id. Omit to name it by --port.")
    var id: String?

    @Option(name: .long, help: "Port of the server.")
    var port: Int?

    @Option(name: .long, help: "Accepted for compatibility; has no effect.")
    var pane: String?

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    @Flag(name: .long, help: "Emit JSON instead of the id.")
    var json = false

    nonisolated func validate() throws {
        _ = try controlRequest(id: id, port: port, pane: nil)
    }

    nonisolated func run() throws {
        _ = try sendServer(verb: XPCVerb.serverUnshare, request: try controlRequest(id: id, port: port, pane: pane), json: json, timeout: serverStopTimeout)
    }
}

struct ServerTailnetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tailnet",
        abstract: "Share a listed server on your tailnet with tailscale serve, printing its id and tailnet URL; --off stops.",
        discussion: """
        Example: batty server tailnet --port 8083

        Runs tailscale serve --bg --https=<port> http://127.0.0.1:<port>, so \
        the server is reachable at https://<this Mac>.<tailnet>.ts.net:<port>/ \
        from your tailnet devices. Needs Tailscale running with HTTPS \
        certificates on. Batty turns off only the mappings it made: on \
        --off, when the server leaves the list, and when Batty quits. A \
        port already served by a mapping Batty didn't make is left alone.
        """
    )

    @Argument(help: "Server id. Omit to name it by --port.")
    var id: String?

    @Option(name: .long, help: "Port of the server.")
    var port: Int?

    @Flag(name: .long, help: "Stop sharing the server on the tailnet.")
    var off = false

    @Option(name: .long, help: "Accepted for compatibility; has no effect.")
    var pane: String?

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    @Flag(name: .long, help: "Emit JSON (serverID, url, tailnetURL, state) instead of the id.")
    var json = false

    nonisolated func validate() throws {
        _ = try controlRequest(id: id, port: port, pane: nil)
    }

    nonisolated func request() throws -> ServerTailnetRequest {
        let control = try controlRequest(id: id, port: port, pane: pane)
        return ServerTailnetRequest(paneID: control.paneID, serverID: control.serverID, port: control.port, off: off ? true : nil)
    }

    nonisolated func run() throws {
        _ = try sendServer(verb: XPCVerb.serverTailnet, request: try request(), json: json, timeout: tailnetTimeout)
    }
}

// MARK: - Capabilities

private nonisolated let nameProperty = CapabilitiesPropertyPayload(cliKind: .option, names: ["--name"], type: "string", description: "Name shown in the Servers list.", required: false)
private nonisolated let noProcessViewProperty = CapabilitiesPropertyPayload(cliKind: .flag, names: ["--no-process-view"], type: "boolean", description: "Don't open a Process Status Pane on the server's process.", required: false, defaultValue: "false")
private nonisolated let splitProperty = CapabilitiesPropertyPayload(cliKind: .option, names: ["--split"], type: "string", description: "Where the terminal Pane goes: right (default) or down.", required: false, enumValues: ServerSplit.allCases.map(\.rawValue))
private nonisolated let paneProperty = CapabilitiesPropertyPayload(cliKind: .option, names: ["--pane"], type: "string", description: "Pane the terminal Pane is split from. Falls back to BATTY_PANE_ID, then the focused pane.", required: false)
private nonisolated let urlProperty = CapabilitiesPropertyPayload(cliKind: .option, names: ["--url"], type: "string", description: "URL to copy and probe. Defaults to http://127.0.0.1:<port>/.", required: false)
private nonisolated let portProperty = CapabilitiesPropertyPayload(cliKind: .option, names: ["--port"], type: "integer", description: "TCP port the server listens on (1-65535).", required: true)
private nonisolated let timeoutProperty = CapabilitiesPropertyPayload(cliKind: .option, names: ["--timeout"], type: "number", description: "Seconds --wait waits, at most 86400. Defaults to 60.", required: false, defaultValue: "60", maximum: Int(WaitTimeout.maximumSeconds))

extension ServerStartCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Runs in a terminal Pane split from the calling Pane, which keeps the keyboard, in the batty process's directory (over MCP, where `batty mcp` started) unless --cwd is set. The same port reuses and restarts the server; other Sessions find it by --name with `server wait`." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "port": portProperty,
            "url": urlProperty,
            "name": CapabilitiesPropertyPayload(cliKind: .option, names: ["--name"], type: "string", description: "Name shown in the Servers list and on the terminal Tab.", required: false),
            "split": splitProperty,
            "pane": paneProperty,
            "cwd": CapabilitiesPropertyPayload(cliKind: .option, names: ["--cwd"], type: "string", description: "Directory the command runs in, absolute or relative to this one. Defaults to this command's working directory. Must be an existing directory.", required: false),
            "no-process-view": noProcessViewProperty,
            "open": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--open"], type: "boolean", description: remoteOpenHelp, required: false, defaultValue: "false"),
            "tailnet": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--tailnet"], type: "boolean", description: remoteTailnetHelp, required: false, defaultValue: "false"),
            "wait": waitProperty,
            "timeout": timeoutProperty,
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON (serverID, name, kind, terminalPaneID, terminalTabID, processPaneID or processPanePending, url, pid, state) instead of the id.", required: false, defaultValue: "false"),
            "command": CapabilitiesPropertyPayload(cliKind: .positional, type: "array", description: "The server command, after --.", required: true),
        ], required: ["port", "command"])
    }

    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        capabilitiesInputSchema.addingRemoteTarget(flags: flags)
    }
}

extension ServerShareCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Fails when nothing of yours listens on the port. Batty never stops or restarts it; `server unshare` unlists it. The same port returns the same server. no-process-view skips the Process Status Pane." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "port": portProperty,
            "name": nameProperty,
            "url": urlProperty,
            "split": CapabilitiesPropertyPayload(cliKind: .option, names: ["--split"], type: "string", description: "Where the Process Status Pane goes: right (default) or down.", required: false, enumValues: ServerSplit.allCases.map(\.rawValue)),
            "pane": CapabilitiesPropertyPayload(cliKind: .option, names: ["--pane"], type: "string", description: "Pane the Process Status Pane is split from. Falls back to BATTY_PANE_ID, then the focused pane.", required: false),
            "no-process-view": noProcessViewProperty,
            "tailnet": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--tailnet"], type: "boolean", description: "Also share the server on your tailnet with tailscale serve.", required: false, defaultValue: "false"),
            "wait": waitProperty,
            "timeout": timeoutProperty,
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON (serverID, name, kind, processPaneID, url, tailnetURL, pid, state) instead of the id.", required: false, defaultValue: "false"),
        ], required: ["port"])
    }

    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        capabilitiesInputSchema.addingRemoteTarget(flags: flags)
    }
}

private nonisolated let waitProperty = CapabilitiesPropertyPayload(cliKind: .flag, names: ["--wait"], type: "boolean", description: "Wait until a process listens on the port, or the url answers HTTP with any status (exit 0), its command exits non-zero (9), or it stops, exits 0 or --timeout passes (10); the reply's waitResult says which.", required: false, defaultValue: "false")

extension ServerListCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Every server unless session or self (no BATTY_SESSION_ID fallback). sessionID is the Session holding its terminal Pane; paths use /tmp, not /private/tmp." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "name": CapabilitiesPropertyPayload(cliKind: .option, names: ["--name"], type: "string", description: "Only the servers with exactly this name.", required: false),
            "session": CapabilitiesPropertyPayload(cliKind: .option, names: ["--session"], type: "string", description: "Only the servers in this session.", required: false),
            "self": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--self"], type: "boolean", description: ListCommand.selfHelp, required: false, defaultValue: "false"),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON ({ servers: [...] }) instead of lines.", required: false, defaultValue: "false"),
        ], conflicts: [
            .mutuallyExclusive(["session", "self"], description: ListCommand.bothMessage),
        ])
    }

    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        capabilitiesInputSchema.addingRemoteTarget(flags: flags)
    }
}

extension ServerServeCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Uses photon when installed, else Batty's built-in server (live reload unless no-inject). The same folder reuses its server." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "dir": CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: "Folder to serve. Defaults to this directory.", required: false),
            "port": CapabilitiesPropertyPayload(cliKind: .option, names: ["--port"], type: "integer", description: "Port to listen on (1-65535). Defaults to a free port.", required: false),
            "open": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--open"], type: "boolean", description: "Also open the site in the default browser; only when the user is watching.", required: false, defaultValue: "false"),
            "tailnet": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--tailnet"], type: "boolean", description: remoteTailnetHelp, required: false, defaultValue: "false"),
            "no-inject": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--no-inject"], type: "boolean", description: "Built-in server only: serve files byte-for-byte, with no live-reload script in HTML.", required: false, defaultValue: "false"),
            "engine": CapabilitiesPropertyPayload(cliKind: .option, names: ["--engine"], type: "string", description: "builtin or photon. Defaults to photon when PhotonHTTP's photon is installed, else builtin. photon fails when it isn't installed.", required: false, enumValues: ServeEngine.allCases.map(\.rawValue)),
            "split": CapabilitiesPropertyPayload(cliKind: .option, names: ["--split"], type: "string", description: "photon only: where its terminal Pane goes: right (default) or down.", required: false, enumValues: ServerSplit.allCases.map(\.rawValue)),
            "pane": CapabilitiesPropertyPayload(cliKind: .option, names: ["--pane"], type: "string", description: "photon only: Pane its terminal Pane is split from. Falls back to BATTY_PANE_ID, then the focused pane.", required: false),
            "no-process-view": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--no-process-view"], type: "boolean", description: "photon only: don't open a Process Status Pane on the server's process.", required: false, defaultValue: "false"),
            "wait": waitProperty,
            "timeout": timeoutProperty,
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON (serverID, url, root, kind, engine, terminalPaneID, terminalTabID, processPaneID or processPanePending, state) instead of the id.", required: false, defaultValue: "false"),
        ])
    }

    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        capabilitiesInputSchema.addingRemoteTarget(flags: flags)
    }
}

private nonisolated func controlSchema(extra: [String: CapabilitiesPropertyPayload] = [:]) -> CapabilitiesInputSchemaPayload {
    CapabilitiesInputSchemaPayload(properties: extra.merging([
        "id": CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: "Server id. Omit to name it by --port.", required: false),
        "port": CapabilitiesPropertyPayload(cliKind: .option, names: ["--port"], type: "integer", description: "Port of the server.", required: false),
        "pane": CapabilitiesPropertyPayload(cliKind: .option, names: ["--pane"], type: "string", description: "Accepted for compatibility; has no effect.", required: false, deprecated: true),
        "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON instead of the id.", required: false, defaultValue: "false"),
    ]) { mine, _ in mine })
}

extension ServerStopCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Closes its Process Status Pane unless that watches another process or is the Session's only Pane; close-terminal also closes the terminal Tab (closedPaneIDs/closedTabIDs). An exitCode with signal set is the requested stop." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        controlSchema(extra: [
            "close-terminal": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--close-terminal"], type: "boolean", description: "Also close the server's terminal Tab.", required: false, defaultValue: "false"),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON (closedPaneIDs, closedTabIDs, state, exitCode, signal, ...) instead of the id.", required: false, defaultValue: "false"),
        ])
    }

    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        capabilitiesInputSchema.addingRemoteTarget(flags: flags)
    }
}

extension ServerRestartCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "The reply's signal is how the stop ended the previous process; the other fields describe the new one." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        controlSchema(extra: [
            "wait": waitProperty,
            "timeout": timeoutProperty,
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON (serverID, port, command, cwd, state, signal, waitResult, ...) instead of the id.", required: false, defaultValue: "false"),
        ])
    }

    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        capabilitiesInputSchema.addingRemoteTarget(flags: flags)
    }
}

extension ServerWaitCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "A port or name may name a server another agent hasn't started yet; an id must exist now. Returns at once if it's already listening." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "id": CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: "Server id.", required: false),
            "port": CapabilitiesPropertyPayload(cliKind: .option, names: ["--port"], type: "integer", description: "Port of the server.", required: false),
            "name": CapabilitiesPropertyPayload(cliKind: .option, names: ["--name"], type: "string", description: "Name of the server, as server list shows it.", required: false),
            "timeout": CapabilitiesPropertyPayload(cliKind: .option, names: ["--timeout"], type: "number", description: "Seconds to wait, at most 86400. Defaults to 60.", required: false, defaultValue: "60", maximum: Int(WaitTimeout.maximumSeconds)),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON (waitResult, exitCode, server) instead of a line.", required: false, defaultValue: "false"),
        ], conflicts: [
            .exactlyOne(["id", "port", "name"], description: missingTargetMessage),
        ])
    }

    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        capabilitiesInputSchema.addingRemoteTarget(flags: flags)
    }
}

extension ServerUnshareCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Closes its Process Status Pane unless that watches another process or is the Session's only Pane." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload { controlSchema() }

    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        capabilitiesInputSchema.addingRemoteTarget(flags: flags)
    }
}

extension ServerTailnetCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Needs Tailscale running with HTTPS certificates on. Batty removes only mappings it made." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "id": CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: "Server id. Omit to name it by --port.", required: false),
            "port": CapabilitiesPropertyPayload(cliKind: .option, names: ["--port"], type: "integer", description: "Port of the server.", required: false),
            "off": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--off"], type: "boolean", description: "Stop sharing the server on the tailnet.", required: false, defaultValue: "false"),
            "pane": CapabilitiesPropertyPayload(cliKind: .option, names: ["--pane"], type: "string", description: "Accepted for compatibility; has no effect.", required: false, deprecated: true),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON (serverID, url, tailnetURL, state) instead of the id.", required: false, defaultValue: "false"),
        ])
    }

    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        capabilitiesInputSchema.addingRemoteTarget(flags: flags)
    }
}
