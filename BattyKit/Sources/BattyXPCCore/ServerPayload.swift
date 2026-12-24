// ServerPayload.swift

import Foundation

/// Payloads for the `serverStart`, `serverShare`, `serverServe`,
/// `serverList`, `serverStop`, `serverRestart`, `serverUnshare`,
/// `serverTailnet` and `serverWait` XPC verbs (#0648, #0692, #0694, #0756). `nonisolated` at the type level for the
/// same reason as every other payload in this module.

/// Where `server start` puts its terminal Pane, split from the calling Pane.
public nonisolated enum ServerSplit: String, Codable, Sendable, CaseIterable {
    case right
    case down
}

public nonisolated enum ServerState: String, Codable, Sendable {
    case starting
    case listening
    case stopping
    case stopped
    case crashed
}

/// How a waited server verb ended (#0756): `listening`; `exited` (the
/// command exited before listening, without a Stop); `stopped` (a Stop, the
/// terminal closed, or the server left the list); `timedOut` (still
/// starting, or no matching server, at the bound).
public nonisolated enum ServerWaitResult: String, Codable, Sendable, CaseIterable {
    case listening
    case exited
    case stopped
    case timedOut
}

/// Whose process holds a started server's port: `terminal` (it descends from
/// the server's terminal), `other` (it came after the command was typed but
/// not from that terminal, as with Docker) or `unknown` (Batty can't find the
/// terminal's shell, so it can't tell).
public nonisolated enum ServerListenerSource: String, Codable, Sendable, CaseIterable {
    case terminal
    case other
    case unknown
}

/// A program on a server's port that isn't that server.
public nonisolated struct ServerPortHolder: Codable, Sendable, Equatable {
    public var pid: Int32
    public var name: String

    public init(pid: Int32, name: String) {
        self.pid = pid
        self.name = name
    }
}

public nonisolated struct ServerStartRequest: Codable, Sendable, Equatable {
    /// The calling Pane; the terminal Pane is split from it. Nil falls back
    /// to the focused Pane.
    public var paneID: UUID?
    public var port: Int
    /// Shell text typed into the terminal.
    public var command: String
    /// Where the command runs: `--cwd` resolved by the CLI, else the CLI's own working directory.
    public var workingDirectory: String
    public var url: String?
    /// Overrides the Servers list row's name.
    public var name: String?
    public var split: ServerSplit?
    /// False skips the Process Status Pane. Nil means open it.
    public var processView: Bool?
    public var wait: Bool?
    public var waitTimeoutSeconds: Double?

    public init(paneID: UUID? = nil, port: Int, command: String, workingDirectory: String, url: String? = nil, name: String? = nil, split: ServerSplit? = nil, processView: Bool? = nil, wait: Bool? = nil, waitTimeoutSeconds: Double? = nil) {
        self.paneID = paneID
        self.port = port
        self.command = command
        self.workingDirectory = workingDirectory
        self.url = url
        self.name = name
        self.split = split
        self.processView = processView
        self.wait = wait
        self.waitTimeoutSeconds = waitTimeoutSeconds
    }
}

/// `batty server share`: tracks a server Batty didn't start. Batty never
/// signals it.
public nonisolated struct ServerShareRequest: Codable, Sendable, Equatable {
    public var paneID: UUID?
    public var port: Int
    public var url: String?
    public var name: String?
    public var split: ServerSplit?
    /// False skips the Process Status Pane. Nil means open it.
    public var processView: Bool?
    /// True also shares the server on the tailnet (#0694).
    public var tailnet: Bool?
    public var wait: Bool?
    public var waitTimeoutSeconds: Double?

    public init(paneID: UUID? = nil, port: Int, url: String? = nil, name: String? = nil, split: ServerSplit? = nil, processView: Bool? = nil, tailnet: Bool? = nil, wait: Bool? = nil, waitTimeoutSeconds: Double? = nil) {
        self.wait = wait
        self.waitTimeoutSeconds = waitTimeoutSeconds
        self.paneID = paneID
        self.port = port
        self.url = url
        self.name = name
        self.split = split
        self.processView = processView
        self.tailnet = tailnet
    }
}

/// `batty server tailnet`: share a tracked server on the tailnet, or stop
/// (`off`). Names the server by id or by port.
public nonisolated struct ServerTailnetRequest: Codable, Sendable, Equatable {
    public var paneID: UUID?
    public var serverID: UUID?
    public var port: Int?
    public var off: Bool?

    public init(paneID: UUID? = nil, serverID: UUID? = nil, port: Int? = nil, off: Bool? = nil) {
        self.paneID = paneID
        self.serverID = serverID
        self.port = port
        self.off = off
    }
}

/// Which server `batty server serve` runs (#0693): Batty's built-in one, or
/// PhotonHTTP's `photon` in a terminal Pane.
public nonisolated enum ServeEngine: String, Codable, Sendable, CaseIterable {
    case builtin
    case photon
}

/// `batty server serve [<dir>]` (#0649). `root` is absolute (the CLI
/// resolves it). `inject` nil means on. `engine` nil picks `photon` when
/// it is found, else the built-in server. `searchPath` is the caller's
/// `PATH`, searched for `photon`.
public nonisolated struct ServerServeRequest: Codable, Sendable, Equatable {
    public var paneID: UUID?
    public var root: String
    public var port: Int?
    public var open: Bool?
    public var inject: Bool?
    public var split: ServerSplit?
    public var engine: ServeEngine?
    public var searchPath: String?
    /// False skips the Process Status Pane of a photon server. Nil means open it.
    public var processView: Bool?
    public var wait: Bool?
    public var waitTimeoutSeconds: Double?

    public init(paneID: UUID? = nil, root: String, port: Int? = nil, open: Bool? = nil, inject: Bool? = nil, split: ServerSplit? = nil, engine: ServeEngine? = nil, searchPath: String? = nil, processView: Bool? = nil, wait: Bool? = nil, waitTimeoutSeconds: Double? = nil) {
        self.wait = wait
        self.waitTimeoutSeconds = waitTimeoutSeconds
        self.processView = processView
        self.paneID = paneID
        self.root = root
        self.port = port
        self.open = open
        self.inject = inject
        self.split = split
        self.engine = engine
        self.searchPath = searchPath
    }
}

/// Names a server by id, or by port (app-wide).
public nonisolated struct ServerControlRequest: Codable, Sendable, Equatable {
    public var paneID: UUID?
    public var serverID: UUID?
    public var port: Int?
    /// `server stop` only: also closes the server's terminal Tab. Restart
    /// and unshare ignore it.
    public var closeTerminal: Bool?
    /// `server restart` only: reply once the server listens, exits or
    /// `waitTimeoutSeconds` passes. Stop and unshare ignore them.
    public var wait: Bool?
    public var waitTimeoutSeconds: Double?

    public init(paneID: UUID? = nil, serverID: UUID? = nil, port: Int? = nil, closeTerminal: Bool? = nil, wait: Bool? = nil, waitTimeoutSeconds: Double? = nil) {
        self.wait = wait
        self.waitTimeoutSeconds = waitTimeoutSeconds
        self.closeTerminal = closeTerminal
        self.paneID = paneID
        self.serverID = serverID
        self.port = port
    }
}

public nonisolated struct ServerReply: Codable, Sendable, Equatable {
    public var serverID: UUID
    public var terminalPaneID: UUID?
    /// The terminal Pane's Tab (the server's terminal); nil for a shared server.
    public var terminalTabID: UUID?
    public var url: String
    public var pid: Int32?
    public var state: ServerState
    public var exitCode: Int?
    /// False when an existing server was reused.
    public var created: Bool
    /// The served folder, for `server serve` (#0649).
    public var root: String?
    public var name: String?
    public var kind: ServerKind?
    /// The engine of a `server serve` entry; nil for other servers.
    public var engine: ServeEngine?
    /// The Process Status Pane watching the listener, when one is open.
    public var processPaneID: UUID?
    /// True when a Process Status Pane will open on the server's first
    /// listener and isn't open yet.
    public var processPanePending: Bool?
    /// Set while the server is shared on the tailnet (#0694).
    public var tailnetURL: String?
    /// Why `share --tailnet` couldn't share on the tailnet; the share stands.
    public var tailnetError: String?
    /// `server stop`: the Panes the stop closed. Nil when none closed.
    public var closedPaneIDs: [UUID]?
    /// `server stop`: the Tabs the stop closed. Nil when none closed.
    public var closedTabIDs: [UUID]?
    /// `server stop`: the Bell Feed rows the close removed (all, and those
    /// still unread). Nil when no Tab closed.
    public var removedBellCount: Int?
    public var removedUnreadBellCount: Int?
    /// How a `--wait` on start, restart, serve or share ended; nil when the request
    /// didn't wait (#0756, #0768).
    public var waitResult: ServerWaitResult?
    /// The same values `server list` shows for the entry.
    public var port: Int?
    public var command: String?
    public var cwd: String?
    /// `server stop` / `restart`: the signal Batty's stop sent that ended the
    /// process (on restart, the previous one); nil when there was nothing to signal.
    public var signal: ServerStopSignal?
    /// The same derivation as `ServerListItem.sessionID`.
    public var sessionID: UUID?
    /// The status of the url's last HTTP probe while it answers; nil before
    /// the first answer or when the last probe got none. A waited restart
    /// reply usually has none: restart clears the last probe, and a wait that
    /// ends on the listening socket returns before the next probe answers.
    public var httpStatus: Int?
    /// Absent for a shared server, and while nothing of the server listens.
    public var listenerSource: ServerListenerSource?
    /// The program that holds the port in the server's place.
    public var portHolder: ServerPortHolder?
    /// Ports the server's command listens on while its own port is quiet.
    public var otherPorts: [Int]?
    /// True while the command waits for the terminal's shell to be ready.
    public var commandPending: Bool?

    public init(serverID: UUID, terminalPaneID: UUID? = nil, terminalTabID: UUID? = nil, url: String, pid: Int32? = nil, state: ServerState, exitCode: Int? = nil, created: Bool, root: String? = nil, name: String? = nil, kind: ServerKind? = nil, processPaneID: UUID? = nil, tailnetURL: String? = nil, tailnetError: String? = nil, engine: ServeEngine? = nil, processPanePending: Bool? = nil, closedPaneIDs: [UUID]? = nil, closedTabIDs: [UUID]? = nil, waitResult: ServerWaitResult? = nil, port: Int? = nil, command: String? = nil, cwd: String? = nil, signal: ServerStopSignal? = nil, removedBellCount: Int? = nil, removedUnreadBellCount: Int? = nil, sessionID: UUID? = nil, httpStatus: Int? = nil) {
        self.sessionID = sessionID
        self.httpStatus = httpStatus
        self.waitResult = waitResult
        self.port = port
        self.command = command
        self.cwd = cwd
        self.signal = signal
        self.processPanePending = processPanePending
        self.closedPaneIDs = closedPaneIDs
        self.closedTabIDs = closedTabIDs
        self.removedBellCount = removedBellCount
        self.removedUnreadBellCount = removedUnreadBellCount
        self.engine = engine
        self.tailnetURL = tailnetURL
        self.tailnetError = tailnetError
        self.root = root
        self.name = name
        self.kind = kind
        self.processPaneID = processPaneID
        self.serverID = serverID
        self.terminalPaneID = terminalPaneID
        self.terminalTabID = terminalTabID
        self.url = url
        self.pid = pid
        self.state = state
        self.exitCode = exitCode
        self.created = created
    }
}

public nonisolated enum ServerStopSignal: String, Codable, Sendable, CaseIterable {
    case sigint = "SIGINT"
    case sigterm = "SIGTERM"
    case sigkill = "SIGKILL"

    public init?(signalNumber: Int32) {
        switch signalNumber {
        case SIGINT: self = .sigint
        case SIGTERM: self = .sigterm
        case SIGKILL: self = .sigkill
        default: return nil
        }
    }
}

/// How a listed server runs: `terminal` (a command in a Batty terminal
/// Pane), `external` (shared; Batty didn't start it), `static` (a folder
/// Batty's built-in server serves) or `photon` (a folder PhotonHTTP serves
/// in a terminal Pane).
public nonisolated enum ServerKind: String, Codable, Sendable, CaseIterable {
    case terminal
    case external
    case `static`
    case photon
}

public nonisolated struct ServerListItem: Codable, Sendable, Equatable {
    public var serverID: UUID
    public var name: String
    public var port: Int
    public var kind: ServerKind
    public var state: ServerState
    public var url: String
    public var tailnetURL: String?
    public var pid: Int32?
    public var terminalPaneID: UUID?
    /// The terminal Pane's Tab (the server's terminal); nil for a shared server.
    public var terminalTabID: UUID?
    public var processPaneID: UUID?
    /// The engine of a `server serve` entry; nil for other servers.
    public var engine: ServeEngine?
    /// The Session holding the terminal Pane, else the Process Status Pane,
    /// else the Pane the server was started from (#0756).
    public var sessionID: UUID?
    /// The status of the url's last HTTP probe while it answers; nil before
    /// the first answer or when the last probe got none.
    public var httpStatus: Int?
    public var command: String?
    public var cwd: String?
    /// The served folder of a `server serve` entry.
    public var root: String?
    /// ISO 8601: when Batty last started (or shared) the server.
    public var startedAt: String?
    /// The same four values as in `ServerReply`.
    public var listenerSource: ServerListenerSource?
    public var portHolder: ServerPortHolder?
    public var otherPorts: [Int]?
    public var commandPending: Bool?

    public init(serverID: UUID, name: String, port: Int, kind: ServerKind, state: ServerState, url: String, tailnetURL: String? = nil, pid: Int32? = nil, terminalPaneID: UUID? = nil, terminalTabID: UUID? = nil, processPaneID: UUID? = nil, engine: ServeEngine? = nil, sessionID: UUID? = nil, httpStatus: Int? = nil, command: String? = nil, cwd: String? = nil, root: String? = nil, startedAt: String? = nil) {
        self.sessionID = sessionID
        self.httpStatus = httpStatus
        self.command = command
        self.cwd = cwd
        self.root = root
        self.startedAt = startedAt
        self.engine = engine
        self.serverID = serverID
        self.name = name
        self.port = port
        self.kind = kind
        self.state = state
        self.url = url
        self.tailnetURL = tailnetURL
        self.pid = pid
        self.terminalPaneID = terminalPaneID
        self.terminalTabID = terminalTabID
        self.processPaneID = processPaneID
    }
}

/// `serverList`: every tracked server, in registration order.
public nonisolated struct ServerListReply: Codable, Sendable, Equatable {
    public var servers: [ServerListItem]

    public init(servers: [ServerListItem]) {
        self.servers = servers
    }
}

/// `batty server wait` (#0756): waits for one server, named by id (must
/// exist now), port or display name (either may appear later).
public nonisolated struct ServerWaitRequest: Codable, Sendable, Equatable {
    public var paneID: UUID?
    public var serverID: UUID?
    public var port: Int?
    public var name: String?
    public var waitTimeoutSeconds: Double?

    public init(paneID: UUID? = nil, serverID: UUID? = nil, port: Int? = nil, name: String? = nil, waitTimeoutSeconds: Double? = nil) {
        self.paneID = paneID
        self.serverID = serverID
        self.port = port
        self.name = name
        self.waitTimeoutSeconds = waitTimeoutSeconds
    }
}

/// `server` is nil only when no server matched before the timeout.
public nonisolated struct ServerWaitReply: Codable, Sendable, Equatable {
    public var waitResult: ServerWaitResult
    public var server: ServerListItem?
    /// The exit code of a server that exited or stopped.
    public var exitCode: Int?

    public init(waitResult: ServerWaitResult, server: ServerListItem? = nil, exitCode: Int? = nil) {
        self.waitResult = waitResult
        self.server = server
        self.exitCode = exitCode
    }
}
