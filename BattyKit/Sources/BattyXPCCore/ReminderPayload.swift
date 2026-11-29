// ReminderPayload.swift

import Foundation

/// Request/reply payloads for the `reminderList` and `reminderCancel` XPC
/// verbs (#0703). Dates are ISO 8601 UTC, like `TopologyReminderPayload`.


/// A nil `sessionID` lists every Session's Reminders.
public nonisolated struct ReminderListRequest: Codable, Sendable, Equatable {
    public let sessionID: UUID?

    public init(sessionID: UUID? = nil) {
        self.sessionID = sessionID
    }
}

public nonisolated struct ReminderListEntry: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        case pending
        case due
    }

    public let id: UUID
    public let sessionID: UUID
    public let sessionName: String?
    public let state: State
    public let dueAt: String?
    public let note: String?
    /// Pending Reminders only.
    public let kind: TopologyReminderPayload.Kind?
    /// Due Reminders only.
    public let read: Bool?

    public init(id: UUID, sessionID: UUID, sessionName: String? = nil, state: State, dueAt: String? = nil, note: String? = nil, kind: TopologyReminderPayload.Kind? = nil, read: Bool? = nil) {
        self.id = id
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.state = state
        self.dueAt = dueAt
        self.note = note
        self.kind = kind
        self.read = read
    }
}

public nonisolated struct ReminderListReply: Codable, Sendable, Equatable {
    public let reminders: [ReminderListEntry]
    /// The request's session filter, echoed; omitted when unfiltered.
    public let sessionID: UUID?

    public init(reminders: [ReminderListEntry], sessionID: UUID? = nil) {
        self.reminders = reminders
        self.sessionID = sessionID
    }
}

public nonisolated struct ReminderCancelRequest: Codable, Sendable, Equatable {
    public let id: UUID

    public init(id: UUID) {
        self.id = id
    }
}

public nonisolated struct ReminderCancelReply: Codable, Sendable, Equatable {
    public let id: UUID
    public let sessionID: UUID
    /// `cancelled` when a pending Reminder was cancelled, `removed` when a due one was removed.
    public let result: Result

    public enum Result: String, Codable, Sendable {
        case cancelled
        case removed
    }

    public init(id: UUID, sessionID: UUID, result: Result) {
        self.id = id
        self.sessionID = sessionID
        self.result = result
    }
}
