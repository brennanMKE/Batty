// PaneWaitPayload.swift

import Foundation

/// `pane wait` (#0710). At least one of `paneID` and `tabID` is set; with
/// both, the Tab must be in the Pane.
public nonisolated struct PaneWaitRequest: Codable, Sendable, Equatable {
    public let paneID: UUID?
    public let tabID: UUID?
    public let waitTimeoutSeconds: Double?

    public init(paneID: UUID?, tabID: UUID?, waitTimeoutSeconds: Double? = nil) {
        self.paneID = paneID
        self.tabID = tabID
        self.waitTimeoutSeconds = waitTimeoutSeconds
    }
}

/// The same keys and `waitResult` values as `TabNewReply` with `--wait`, plus `command`.
public nonisolated struct PaneWaitReply: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let paneID: UUID
    public let tabID: UUID
    public let exitCode: Int?
    public let durationMs: Int?
    public let waitResult: CommandWaitResult
    /// The same string `pane state` reports for the Tab.
    public let command: String?

    public init(sessionID: UUID, paneID: UUID, tabID: UUID, exitCode: Int?, durationMs: Int?, waitResult: CommandWaitResult, command: String? = nil) {
        self.command = command
        self.sessionID = sessionID
        self.paneID = paneID
        self.tabID = tabID
        self.exitCode = exitCode
        self.durationMs = durationMs
        self.waitResult = waitResult
    }
}

public nonisolated struct PaneStateRequest: Codable, Sendable, Equatable {
    public let paneID: UUID?
    public let tabID: UUID?

    public init(paneID: UUID?, tabID: UUID?) {
        self.paneID = paneID
        self.tabID = tabID
    }
}

public nonisolated enum CommandRunStateName: String, Codable, Sendable, Equatable, CaseIterable {
    case none
    case pending
    case running
    case exited
    case notRun
}

/// Dates are ISO 8601 UTC strings; nil fields are omitted from the JSON.
public nonisolated struct PaneStateReply: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let paneID: UUID
    public let tabID: UUID
    public let state: CommandRunStateName
    public let command: String?
    public let exitCode: Int?
    public let durationMs: Int?
    public let startedAt: String?
    public let endedAt: String?
    /// Set when the Tab is a tracked server's terminal Tab (#0756); its
    /// `state` stays `none`, because no `--command` run is recorded there.
    public let server: ServerListItem?

    public init(sessionID: UUID, paneID: UUID, tabID: UUID, state: CommandRunStateName, command: String? = nil, exitCode: Int? = nil, durationMs: Int? = nil, startedAt: String? = nil, endedAt: String? = nil, server: ServerListItem? = nil) {
        self.server = server
        self.sessionID = sessionID
        self.paneID = paneID
        self.tabID = tabID
        self.state = state
        self.command = command
        self.exitCode = exitCode
        self.durationMs = durationMs
        self.startedAt = startedAt
        self.endedAt = endedAt
    }
}
