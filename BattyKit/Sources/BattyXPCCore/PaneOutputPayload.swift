// PaneOutputPayload.swift

import Foundation

/// Bounds for `pane output`, checked by the CLI and again by the app.
public nonisolated enum PaneOutputLimits {
    public static let defaultLines = 100
    public static let maximumLines = 1000
    public static let maximumBytes = 256 * 1024
}

/// `pane output`. At least one of `paneID` and `tabID` is set; with both,
/// the Tab must be in the Pane. A nil `tail` means the default.
public nonisolated struct PaneOutputRequest: Codable, Sendable, Equatable {
    public let paneID: UUID?
    public let tabID: UUID?
    public let tail: Int?

    public init(paneID: UUID?, tabID: UUID?, tail: Int? = nil) {
        self.paneID = paneID
        self.tabID = tabID
        self.tail = tail
    }
}

/// The last lines of an agent-opened Tab, oldest first, with its command's
/// state. `truncated` is true when the byte cap dropped lines. Nil fields
/// are omitted from the JSON.
public nonisolated struct PaneOutputReply: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let paneID: UUID
    public let tabID: UUID
    public let state: CommandRunStateName
    public let exitCode: Int?
    public let lines: [String]
    public let truncated: Bool

    public init(sessionID: UUID, paneID: UUID, tabID: UUID, state: CommandRunStateName, exitCode: Int? = nil, lines: [String], truncated: Bool) {
        self.sessionID = sessionID
        self.paneID = paneID
        self.tabID = tabID
        self.state = state
        self.exitCode = exitCode
        self.lines = lines
        self.truncated = truncated
    }
}
