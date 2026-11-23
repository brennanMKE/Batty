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

    public init(tabID: UUID? = nil) {
        self.tabID = tabID
    }
}

public nonisolated struct TabCloseReply: Codable, Sendable, Equatable {
    public let tabID: UUID
    public let paneClosed: Bool
    public let sessionClosed: Bool

    public init(tabID: UUID, paneClosed: Bool = false, sessionClosed: Bool = false) {
        self.tabID = tabID
        self.paneClosed = paneClosed
        self.sessionClosed = sessionClosed
    }
}
