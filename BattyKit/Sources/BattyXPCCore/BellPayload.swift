// BellPayload.swift

import Foundation

/// Where a Bell Feed row came from: a bare BEL, an OSC 9/777 notification,
/// `batty notify`, or Batty itself (the memory-footprint warning).
public nonisolated enum BellSource: String, Codable, Sendable, Equatable {
    case bell, osc, cli, system
    /// A remote terminal event, such as another client taking control.
    case remote
}

/// `sessionID` filters (no fallback to `BATTY_SESSION_ID`).
public nonisolated struct BellListRequest: Codable, Sendable, Equatable {
    public let sessionID: UUID?
    public let unreadOnly: Bool

    public init(sessionID: UUID?, unreadOnly: Bool) {
        self.sessionID = sessionID
        self.unreadOnly = unreadOnly
    }
}

/// One Feed row. Dates are ISO 8601 UTC strings. The four ids are nil for
/// the system entry; nil fields are omitted from the JSON.
public nonisolated struct BellListEntryPayload: Codable, Sendable, Equatable {
    public let id: UUID
    public let time: String
    public let firstTime: String
    public let windowID: UUID?
    public let sessionID: UUID?
    public let paneID: UUID?
    public let tabID: UUID?
    public let path: String
    public let title: String?
    public let body: String?
    public let summary: String?
    public let source: BellSource
    public let repeatCount: Int
    public let seen: Bool

    public init(id: UUID, time: String, firstTime: String, windowID: UUID?, sessionID: UUID?, paneID: UUID?, tabID: UUID?, path: String, title: String?, body: String?, summary: String?, source: BellSource, repeatCount: Int, seen: Bool) {
        self.id = id
        self.time = time
        self.firstTime = firstTime
        self.windowID = windowID
        self.sessionID = sessionID
        self.paneID = paneID
        self.tabID = tabID
        self.path = path
        self.title = title
        self.body = body
        self.summary = summary
        self.source = source
        self.repeatCount = repeatCount
        self.seen = seen
    }
}

/// `sessionID` and `unreadOnly` echo the request's filters, so an empty
/// `entries` can't be mistaken for the wrong Session.
public nonisolated struct BellListReply: Codable, Sendable, Equatable {
    public let entries: [BellListEntryPayload]
    public let sessionID: UUID?
    public let unreadOnly: Bool

    public init(entries: [BellListEntryPayload], sessionID: UUID? = nil, unreadOnly: Bool = false) {
        self.entries = entries
        self.sessionID = sessionID
        self.unreadOnly = unreadOnly
    }
}

public nonisolated enum BellClearTarget: Codable, Sendable, Equatable {
    case session(UUID)
    case tab(UUID)
    case all
}

public nonisolated struct BellClearRequest: Codable, Sendable, Equatable {
    public let target: BellClearTarget

    public init(target: BellClearTarget) {
        self.target = target
    }
}

/// Names the resolved target: exactly one of `sessionID`, `tabID` or
/// `all` is set when built from a target; nil keys are omitted.
public nonisolated struct BellClearReply: Codable, Sendable, Equatable {
    public let marked: Int
    public let sessionID: UUID?
    public let tabID: UUID?
    public let all: Bool?

    public init(marked: Int) {
        self.marked = marked
        self.sessionID = nil
        self.tabID = nil
        self.all = nil
    }

    public init(marked: Int, target: BellClearTarget) {
        self.marked = marked
        switch target {
        case .session(let id):
            self.sessionID = id; self.tabID = nil; self.all = nil
        case .tab(let id):
            self.sessionID = nil; self.tabID = id; self.all = nil
        case .all:
            self.sessionID = nil; self.tabID = nil; self.all = true
        }
    }
}

public nonisolated struct BellJumpReply: Codable, Sendable, Equatable {
    public let jumped: Bool
    public let id: UUID?
    public let sessionID: UUID?
    public let paneID: UUID?
    public let tabID: UUID?

    public init(jumped: Bool, id: UUID? = nil, sessionID: UUID? = nil, paneID: UUID? = nil, tabID: UUID? = nil) {
        self.jumped = jumped
        self.id = id
        self.sessionID = sessionID
        self.paneID = paneID
        self.tabID = tabID
    }
}

public nonisolated struct SessionMuteRequest: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let muted: Bool

    public init(sessionID: UUID, muted: Bool) {
        self.sessionID = sessionID
        self.muted = muted
    }
}

public nonisolated struct SessionMuteReply: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let muted: Bool

    public init(sessionID: UUID, muted: Bool) {
        self.sessionID = sessionID
        self.muted = muted
    }
}
