// PaneClosePayload.swift

import Foundation

/// Request/reply payloads for the `paneClose` XPC verb (#0283) — the second
/// mutating verb on this transport, following #0282's `paneSplit` pattern.
/// `nonisolated` at the type level for the same reason as every other
/// payload in this module: under this package's
/// `.defaultIsolation(MainActor.self)`, an unannotated struct's synthesized
/// `Codable` conformance is itself main-actor-isolated and fails to compile
/// from XPC's own queues. Nesting does not propagate the guard, so this type
/// carries its own off-actor round-trip test rather than relying on
/// `PaneSplitRequest`'s.

/// `paneID == nil` means "no explicit target" — the CLI's own
/// `BattyTargetResolver` chain (`--pane` flag → `BATTY_PANE_ID` env) came up
/// empty, so the app falls back to its own focused-pane resolution
/// (`AppStateStore.focusedPaneIDFallback()`), the same three-tier chain
/// `PaneSplitRequest.paneID` uses.
public nonisolated struct PaneCloseRequest: Codable, Sendable, Equatable {
    public let paneID: UUID?
    /// Absent (an older CLI) means false.
    public let force: Bool?

    public init(paneID: UUID?, force: Bool? = nil) {
        self.paneID = paneID
        self.force = force
    }
}

/// Names what the close removed so an agent can confirm it: the Pane, its
/// Session, the Pane's Tabs in order, and whether the Session closed with
/// it, and the Bell Feed rows the close removed (all, and those still
/// unread). Every field is optional so an older app's empty reply still decodes.
public nonisolated struct PaneCloseReply: Codable, Sendable, Equatable {
    public let paneID: UUID?
    public let sessionID: UUID?
    public let closedTabIDs: [UUID]?
    public let sessionClosed: Bool?
    public let removedBellCount: Int?
    public let removedUnreadBellCount: Int?
    /// The tracked commands a forced close ended, in Tab order; nil when none was running.
    public let endedCommands: [String]?

    public init(paneID: UUID? = nil, sessionID: UUID? = nil, closedTabIDs: [UUID]? = nil, sessionClosed: Bool? = nil, removedBellCount: Int? = nil, removedUnreadBellCount: Int? = nil, endedCommands: [String]? = nil) {
        self.endedCommands = endedCommands
        self.paneID = paneID
        self.sessionID = sessionID
        self.closedTabIDs = closedTabIDs
        self.sessionClosed = sessionClosed
        self.removedBellCount = removedBellCount
        self.removedUnreadBellCount = removedUnreadBellCount
    }
}
