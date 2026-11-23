// BellListPayloadBuilder.swift

import Foundation

enum BellListPayloadBuilder {
    /// Keeps the Feed's newest-first order. `message` splits on its first
    /// newline into title and body, the shape `batty notify` stores.
    static func entries(
        _ feed: [BellFeedEntry],
        sessionID: UUID?,
        unreadOnly: Bool,
        pathLabel: (BellFeedEntry) -> String
    ) -> [BellListEntryPayload] {
        let format = Date.ISO8601FormatStyle()
        return feed.compactMap { entry in
            if unreadOnly && entry.seen { return nil }
            if let sessionID, entry.sessionID != sessionID { return nil }
            let isSystem = entry.windowID == BellFeedEntry.systemID
            var title: String?
            var body: String?
            if let message = entry.message {
                if let newline = message.firstIndex(of: "\n") {
                    title = String(message[..<newline])
                    let rest = String(message[message.index(after: newline)...])
                    body = rest.isEmpty ? nil : rest
                } else {
                    title = message
                }
            }
            return BellListEntryPayload(
                id: entry.id,
                time: entry.timestamp.formatted(format),
                firstTime: entry.firstOccurrenceAt.formatted(format),
                windowID: isSystem ? nil : entry.windowID,
                sessionID: isSystem ? nil : entry.sessionID,
                paneID: isSystem ? nil : entry.paneID,
                tabID: isSystem ? nil : entry.tabID,
                path: pathLabel(entry),
                title: title,
                body: body,
                summary: entry.summary,
                source: entry.source,
                repeatCount: entry.repeatCount,
                seen: entry.seen
            )
        }
    }
}
