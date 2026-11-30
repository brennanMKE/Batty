// SessionClosePayload.swift

import Foundation

/// Request/reply payloads for the `sessionClose` XPC verb (#0382) —
/// following #0282's `paneSplit` mutation-verb pattern, and reusing
/// `PaneCloseRequest`/`PaneCloseReply`'s shape one tier up. `nonisolated`
/// at the type level for the same reason as every other payload in this
/// module: under this package's `.defaultIsolation(MainActor.self)`, an
/// unannotated struct's synthesized `Codable` conformance is itself
/// main-actor-isolated and fails to compile from XPC's own queues. Nesting
/// does not propagate the guard, so this type carries its own off-actor
/// round-trip test rather than relying on another payload's.

/// `sessionID == nil` means "no explicit target" — the CLI's own
/// `BattyTargetResolver` chain (`--session` flag → `BATTY_SESSION_ID` env)
/// came up empty, so the app falls back to its own focused-session
/// resolution (`AppStateStore.focusedSessionIDFallback()`), the same
/// fallback `SessionFocusRequest.sessionID` uses.
public nonisolated struct SessionCloseRequest: Codable, Sendable, Equatable {
    public let sessionID: UUID?
    /// Absent (an older CLI) means false.
    public let force: Bool?

    public init(sessionID: UUID?, force: Bool? = nil) {
        self.sessionID = sessionID
        self.force = force
    }
}

/// Names the closed Session and the Panes (tree order) and Tabs (Pane
/// order) it took with it, and the Bell Feed rows the close removed (all,
/// and those still unread). Every field is optional so an older app's empty
/// reply still decodes.
public nonisolated struct SessionCloseReply: Codable, Sendable, Equatable {
    public let sessionID: UUID?
    public let closedPaneIDs: [UUID]?
    public let closedTabIDs: [UUID]?
    public let removedBellCount: Int?
    public let removedUnreadBellCount: Int?
    /// The tracked commands a forced close ended, in Tab order; nil when none was running.
    public let endedCommands: [String]?

    public init(sessionID: UUID? = nil, closedPaneIDs: [UUID]? = nil, closedTabIDs: [UUID]? = nil, removedBellCount: Int? = nil, removedUnreadBellCount: Int? = nil, endedCommands: [String]? = nil) {
        self.endedCommands = endedCommands
        self.sessionID = sessionID
        self.closedPaneIDs = closedPaneIDs
        self.closedTabIDs = closedTabIDs
        self.removedBellCount = removedBellCount
        self.removedUnreadBellCount = removedUnreadBellCount
    }
}
