// ProjectPayload.swift

import Foundation

/// Payloads for the `projectList` and `projectOpen` XPC verbs. `nonisolated` at the type level for the same reason as every
/// other payload in this module.

/// One saved Project as `batty project list` shows it. `rootPath` is the
/// absolute path on this Mac, or empty for a Project that names none; the human-readable listing abbreviates the home
/// directory to `~` on the CLI side, `--json` keeps it absolute. `look` is
/// nil from an app older than the field, so `--json` then omits it.
public nonisolated struct ProjectListEntry: Codable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let rootPath: String
    public let paneCount: Int
    /// A Session opened from this Project exists in some Window.
    public let isOpen: Bool
    public let look: ProjectLookPayload?
    /// Set only in a build with Remote Terminals, for a Project with a remote.
    public let remote: ProjectRemotePayload?
    /// A `ProjectOpensOnOption` raw value.
    public let opensOn: String?
    /// The saved `isShared`; nil from an app older than the field.
    public let shared: Bool?

    public init(
        id: UUID, name: String, rootPath: String, paneCount: Int, isOpen: Bool, look: ProjectLookPayload? = nil,
        remote: ProjectRemotePayload? = nil, opensOn: String? = nil, shared: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.rootPath = rootPath
        self.paneCount = paneCount
        self.isOpen = isOpen
        self.look = look
        self.remote = remote
        self.opensOn = opensOn
        self.shared = shared
    }
}

/// Where a Project's terminals open, as `--opens-on` takes it. Sent as its
/// raw value: a Codable enum would grow the `batty` binary for no gain.
public nonisolated enum ProjectOpensOnOption: String, Sendable, CaseIterable {
    case thisMac = "this-mac"
    case remote
}

/// A Project's server and the folder on it.
public nonisolated struct ProjectRemotePayload: Codable, Sendable, Equatable {
    /// The paired server's name, else the stored one.
    public let server: String
    /// The server's full key pin, hex.
    public let pin: String
    /// The folder on the server, as stored.
    public let rootPath: String

    public init(server: String, pin: String, rootPath: String) {
        self.server = server
        self.pin = pin
        self.rootPath = rootPath
    }
}

/// A saved Project's look, in the units the `project create`/`edit` flags
/// take, so an agent can check a save against what it asked for.
public nonisolated struct ProjectLookPayload: Codable, Sendable, Equatable {
    /// Palette name, as `--color` takes it.
    public let color: String
    /// `#RRGGBB`; wins over `color` when set.
    public let colorHex: String?
    /// As `--symbol` takes it.
    public let symbol: String
    /// Wins over `symbol` when set.
    public let symbolName: String?
    /// Nil follows Settings for that appearance.
    public let themeDark: String?
    public let themeLight: String?
    /// Nil follows Settings.
    public let background: ProjectBackgroundLookPayload?
    public let tabCount: Int
    public let startupCommandCount: Int
    public let runStartupCommandsOnOpen: Bool

    public init(
        color: String, colorHex: String?, symbol: String, symbolName: String?,
        themeDark: String?, themeLight: String?, background: ProjectBackgroundLookPayload?,
        tabCount: Int, startupCommandCount: Int, runStartupCommandsOnOpen: Bool
    ) {
        self.color = color
        self.colorHex = colorHex
        self.symbol = symbol
        self.symbolName = symbolName
        self.themeDark = themeDark
        self.themeLight = themeLight
        self.background = background
        self.tabCount = tabCount
        self.startupCommandCount = startupCommandCount
        self.runStartupCommandsOnOpen = runStartupCommandsOnOpen
    }
}

/// The image fields are nil when the Project sets only terminal opacity.
public nonisolated struct ProjectBackgroundLookPayload: Codable, Sendable, Equatable {
    /// The `id` `batty background list` shows: the Background Sets URL of a
    /// hosted image, otherwise the digest.
    public let id: String?
    public let digest: String?
    /// The image's file name without its extension.
    public let name: String?
    /// Percent, as `--opacity` takes it.
    public let opacity: Int?
    /// Percent, as `--terminal-opacity` takes it.
    public let terminalOpacity: Int

    public init(id: String?, digest: String?, name: String?, opacity: Int?, terminalOpacity: Int) {
        self.id = id
        self.digest = digest
        self.name = name
        self.opacity = opacity
        self.terminalOpacity = terminalOpacity
    }
}

/// Saved Projects in store order. There is no request payload.
public nonisolated struct ProjectListReply: Codable, Sendable, Equatable {
    public let projects: [ProjectListEntry]

    public init(projects: [ProjectListEntry]) {
        self.projects = projects
    }
}

/// `openNew` asks for another Session even when one from the Project is
/// already open (`batty project open --new`). There is deliberately no field
/// that skips the startup-command trust prompt: commands never run without
/// the user's consent.
public nonisolated struct ProjectOpenRequest: Codable, Sendable, Equatable {
    public let name: String
    public let openNew: Bool
    /// A paired server's short name: open there this one time (#0930).
    public let server: String?

    /// How long the app holds a `projectOpen` reply for the user to answer
    /// the startup-command trust sheet before it withdraws the sheet and
    /// replies `awaitingConfirmation`. The CLI waits a little longer than
    /// this so the app's reply, not a client timeout, ends the call.
    public static let confirmationBoundSeconds = 120

    public init(name: String, openNew: Bool = false, server: String? = nil) {
        self.name = name
        self.openNew = openNew
        self.server = server
    }
}

public nonisolated struct ProjectOpenReply: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        /// The Session exists (created or focused); `sessionID` and `paneID`
        /// are set.
        case opened
        /// The Project's startup commands need the user's approval and the
        /// sheet in Batty was not answered within the app's bound. Nothing
        /// was opened and the request was withdrawn; `sessionID` and
        /// `paneID` are nil.
        case awaitingConfirmation
    }

    public let status: Status
    /// The Project's stored name (the request's name matches
    /// case-insensitively).
    public let name: String
    public let sessionID: UUID?
    /// The Session's focused Pane.
    public let paneID: UUID?
    /// `false` when an existing Session was focused instead.
    public let created: Bool
    /// The short name of the server the Session's terminals run on; set
    /// only when the request named one.
    public let server: String?
    /// `true` when the request named a server but the Session's terminals
    /// run on this Mac (the server is this Mac's own). Nil from an app that
    /// predates it.
    public let onThisMac: Bool?
    /// `true` when the Project was already running on its server: the new
    /// Session shows that, and nothing was started. Otherwise nil.
    public let attached: Bool?
    /// What the user would be told about the Session, such as Tabs that
    /// couldn't start.
    public let note: String?

    public init(status: Status, name: String, sessionID: UUID?, paneID: UUID?, created: Bool, server: String? = nil, onThisMac: Bool? = nil, attached: Bool? = nil, note: String? = nil) {
        self.status = status
        self.name = name
        self.sessionID = sessionID
        self.paneID = paneID
        self.created = created
        self.server = server
        self.onThisMac = onThisMac
        self.attached = attached
        self.note = note
    }
}

/// `batty project create` (no `target`) and `batty project edit <target>`.
/// A nil field keeps the stored value on edit and takes the default on
/// create. There is deliberately no field that approves startup commands.
public nonisolated struct ProjectWriteRequest: Codable, Sendable, Equatable {
    public enum LayoutSource: Codable, Sendable, Equatable {
        case preset(String)
        case document(ProjectLayoutDocument)
        /// The Session to capture; nil is the focused Session.
        case fromSession(UUID?)
    }

    public enum BackgroundChoice: Codable, Sendable, Equatable {
        case hosted(set: String, title: String)
        case hostedID(String)
        case myImage(digest: String)
        /// An absolute path; the CLI resolves relative ones.
        case file(String)
        case none
    }

    /// Edit only: the Project's name or UUID.
    public var target: String?
    public var name: String?
    public var rootPath: String?
    /// `--no-path`: the Project names no folder on this Mac. Optional so an
    /// older app still decodes the request, and one without it keeps its bytes.
    public var clearRoot: Bool?
    public var color: String?
    public var colorHex: String?
    public var symbol: String?
    public var symbolName: String?
    public var themeDark: String?
    public var themeLight: String?
    public var clearTheme: Bool
    public var layout: LayoutSource?
    public var background: BackgroundChoice?
    public var imageOpacityPercent: Int?
    public var terminalOpacityPercent: Int?
    public var startupCommands: [String]?
    public var callerSessionID: UUID?
    /// A paired server as typed: short name, hostname or pin prefix.
    public var remoteServer: String?
    /// `--no-remote`. Optional so a request without it keeps its bytes.
    public var clearRemote: Bool?
    /// The folder on the server, as typed.
    public var remoteRoot: String?
    /// A `ProjectOpensOnOption` raw value.
    public var opensOn: String?
    /// nil keeps the stored value on edit and means local on create.
    /// Optional so a request without it keeps its bytes.
    public var shared: Bool?

    /// Whether the request sets or clears any remote field.
    public var hasRemoteFields: Bool { remoteServer != nil || clearRemote == true || remoteRoot != nil || opensOn != nil }

    /// A hosted image may need downloading before the reply.
    public static let timeoutSeconds = 90

    public init(
        target: String? = nil, name: String? = nil, rootPath: String? = nil, clearRoot: Bool? = nil,
        color: String? = nil, colorHex: String? = nil, symbol: String? = nil, symbolName: String? = nil,
        themeDark: String? = nil, themeLight: String? = nil, clearTheme: Bool = false,
        layout: LayoutSource? = nil, background: BackgroundChoice? = nil,
        imageOpacityPercent: Int? = nil, terminalOpacityPercent: Int? = nil,
        startupCommands: [String]? = nil, callerSessionID: UUID? = nil,
        remoteServer: String? = nil, clearRemote: Bool? = nil, remoteRoot: String? = nil, opensOn: String? = nil,
        shared: Bool? = nil
    ) {
        self.target = target
        self.name = name
        self.rootPath = rootPath
        self.clearRoot = clearRoot
        self.color = color
        self.colorHex = colorHex
        self.symbol = symbol
        self.symbolName = symbolName
        self.themeDark = themeDark
        self.themeLight = themeLight
        self.clearTheme = clearTheme
        self.layout = layout
        self.background = background
        self.imageOpacityPercent = imageOpacityPercent
        self.terminalOpacityPercent = terminalOpacityPercent
        self.startupCommands = startupCommands
        self.callerSessionID = callerSessionID
        self.remoteServer = remoteServer
        self.clearRemote = clearRemote
        self.remoteRoot = remoteRoot
        self.opensOn = opensOn
        self.shared = shared
    }
}

public nonisolated struct ProjectWriteReply: Codable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let rootPath: String
    public let paneCount: Int
    public let tabCount: Int
    public let created: Bool
    public let warnings: [String]
    /// Changed fields an open Session picks up only the next time the
    /// Project opens (`layout`, `remote`).
    public let appliesOnNextOpen: [String]
    /// What is now stored; nil from an app older than the field.
    public let look: ProjectLookPayload?
    /// As in `ProjectListEntry`.
    public let remote: ProjectRemotePayload?
    public let opensOn: String?
    /// The saved `isShared`; nil from an app older than the field.
    public let shared: Bool?

    public init(
        id: UUID, name: String, rootPath: String, paneCount: Int, tabCount: Int, created: Bool,
        warnings: [String], appliesOnNextOpen: [String], look: ProjectLookPayload? = nil,
        remote: ProjectRemotePayload? = nil, opensOn: String? = nil, shared: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.rootPath = rootPath
        self.paneCount = paneCount
        self.tabCount = tabCount
        self.created = created
        self.warnings = warnings
        self.appliesOnNextOpen = appliesOnNextOpen
        self.look = look
        self.remote = remote
        self.opensOn = opensOn
        self.shared = shared
    }
}
