// AppStateStore+BellCLI.swift

import Foundation

public enum BellCLIError: Error, Equatable, Sendable {
    case unknownSession
    case unknownTab

    public var message: String {
        switch self {
        case .unknownSession: "unknown session id"
        case .unknownTab: "unknown tab id"
        }
    }
}

extension AppStateStore {
    /// The Feed row label: "Batty" for the system entry, the server's name for a
    /// permission prompt without a Tab, "(closed)" when the row no longer resolves. Shared by `BellFeedView` and `batty bell list`.
    func bellFeedPathLabel(for entry: BellFeedEntry) -> String {
        if entry.sessionID == BellFeedEntry.systemID {
            if let prompt = entry.prompt,
               let server = remoteServerDirectory.servers.first(where: { $0.pin == prompt.pin }).map(promptServerName) ?? prompt.serverName {
                return server
            }
            return String(localized: "Batty")
        }
        // Search all windows' sessions to find the owning session (#0239:
        // entries can belong to any window's sessions, not just windows[0]).
        let allSessions = windows.flatMap { $0.sessions }
        guard let session = allSessions.first(where: { $0.id == entry.sessionID }),
              let pane = session.tree.allPanes.first(where: { $0.id == entry.paneID }),
              let tab = pane.tabs.first(where: { $0.id == entry.tabID })
        else {
            return String(localized: "(closed)")
        }
        let paneIndex = (session.tree.allPanes.firstIndex(where: { $0.id == pane.id }) ?? 0) + 1
        let tabIndex = (pane.tabs.firstIndex(where: { $0.id == tab.id }) ?? 0) + 1
        let tabLabel = AppStateStore.tabLabel(for: tab, tabIndex: tabIndex)
        return BellFeedEntry.pathLabel(sessionTitle: session.title, paneIndex: paneIndex, tabLabel: tabLabel)
    }

    func bellListForXPC(_ request: BellListRequest) -> Result<BellListReply, BellCLIError> {
        if let sessionID = request.sessionID, session(id: sessionID) == nil {
            return .failure(.unknownSession)
        }
        let entries = BellListPayloadBuilder.entries(
            bellFeed.entries,
            sessionID: request.sessionID,
            unreadOnly: request.unreadOnly,
            pathLabel: { bellFeedPathLabel(for: $0) }
        )
        return .success(BellListReply(entries: entries, sessionID: request.sessionID, unreadOnly: request.unreadOnly))
    }

    /// Mark All Read, scoped: rows stay in the Feed and nothing moves focus.
    func markBellsSeenForXPC(_ target: BellClearTarget) -> Result<Int, BellCLIError> {
        let ids: [UUID]
        switch target {
        case .all:
            let unread = bellFeed.unseenCount
            markAllBellsSeen()
            return .success(unread)
        case .session(let id):
            guard session(id: id) != nil else { return .failure(.unknownSession) }
            ids = bellFeed.entries.filter { !$0.seen && $0.sessionID == id }.map(\.id)
        case .tab(let id):
            guard windows.contains(where: { $0.locate(tabID: id) != nil }) else { return .failure(.unknownTab) }
            ids = bellFeed.entries.filter { !$0.seen && $0.tabID == id }.map(\.id)
        }
        for id in ids {
            markBellSeen(id: id)
        }
        return .success(ids.count)
    }

    /// The same in-memory write as the Sidebar's Mute/Unmute Notifications.
    func setSessionMutedForXPC(sessionID: UUID, muted: Bool) -> Result<SessionMuteReply, BellCLIError> {
        guard let session = session(id: sessionID) else { return .failure(.unknownSession) }
        if session.notificationsMuted != muted {
            session.notificationsMuted = muted
        }
        return .success(SessionMuteReply(sessionID: sessionID, muted: muted))
    }
}
