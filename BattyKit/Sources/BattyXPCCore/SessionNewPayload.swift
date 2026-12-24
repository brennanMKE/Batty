// SessionNewPayload.swift

import Foundation

/// Request for `XPCVerb.sessionNew` (#1140). `path` is absolute.
public nonisolated struct SessionNewRequest: Codable, Sendable, Equatable {
    public let path: String

    public init(path: String) {
        self.path = path
    }
}

/// The Session that this request made, and its focused Pane.
public nonisolated struct SessionNewReply: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let paneID: UUID

    public init(sessionID: UUID, paneID: UUID) {
        self.sessionID = sessionID
        self.paneID = paneID
    }
}
