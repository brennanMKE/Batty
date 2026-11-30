// TabEditPayload.swift

import Foundation

/// Request/reply payloads for the `tabRename` and `tabClose` XPC verbs
/// (#0703). A nil `tabID` means the app uses its focused Tab.


/// A nil `title` resets the Tab to its automatic name.
public nonisolated struct TabRenameRequest: Codable, Sendable, Equatable {
    public let tabID: UUID?
    public let title: String?

    public init(tabID: UUID? = nil, title: String? = nil) {
        self.tabID = tabID
        self.title = title
    }
}

/// `title` is the title the Tab now shows.
public nonisolated struct TabRenameReply: Codable, Sendable, Equatable {
    public let tabID: UUID
    public let title: String

    public init(tabID: UUID, title: String) {
        self.tabID = tabID
        self.title = title
    }
}

public nonisolated struct TabCloseRequest: Codable, Sendable, Equatable {
    public let tabID: UUID?
    /// Absent (an older CLI) means false.
    public let force: Bool?

    public init(tabID: UUID? = nil, force: Bool? = nil) {
        self.tabID = tabID
        self.force = force
    }
}

/// `removedBellCount` / `removedUnreadBellCount`: the Bell Feed rows the
/// close removed (all, and those still unread).
public nonisolated struct TabCloseReply: Codable, Sendable, Equatable {
    public let tabID: UUID
    public let paneClosed: Bool
    public let sessionClosed: Bool
    public let removedBellCount: Int?
    public let removedUnreadBellCount: Int?
    /// The tracked command a forced close ended; nil when none was running.
    public let endedCommand: String?

    public init(tabID: UUID, paneClosed: Bool = false, sessionClosed: Bool = false, removedBellCount: Int? = nil, removedUnreadBellCount: Int? = nil, endedCommand: String? = nil) {
        self.endedCommand = endedCommand
        self.tabID = tabID
        self.paneClosed = paneClosed
        self.sessionClosed = sessionClosed
        self.removedBellCount = removedBellCount
        self.removedUnreadBellCount = removedUnreadBellCount
    }
}
