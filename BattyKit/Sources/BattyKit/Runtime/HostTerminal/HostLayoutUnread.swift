// HostLayoutUnread.swift

import BattyXPCCore
import Foundation

nonisolated extension HostLayoutSnapshot {
    /// What still waited for the user: the unread Bell Feed rows and due
    /// Reminders of the Sessions in the layout. A text can hold a secret, so
    /// a read one leaves the file with the next write.
    struct Unread: Codable, Sendable, Equatable {
        var bells: [Bell] = []
        var reminders: [DueReminder] = []

        var isEmpty: Bool { bells.isEmpty && reminders.isEmpty }
    }

    /// An unread Bell Feed row. Its Window, Session and Pane are looked up by
    /// the Tab on restore.
    struct Bell: Codable, Sendable, Equatable {
        var id: UUID
        var tabID: UUID
        var timestamp: Date
        var firstOccurrenceAt: Date?
        var message: String?
        var summary: String?
        /// A `BellSource` raw value, kept as a string so an unknown one
        /// doesn't cost the row.
        var source: String?
        /// Written only for a row that stands for more than one alert.
        var repeatCount: Int?
    }

    /// A Reminder that came due and wasn't read.
    struct DueReminder: Codable, Sendable, Equatable {
        var id: UUID
        var sessionID: UUID
        var note: String?
        var createdAt: Date
        var dueAt: Date
        var firedAt: Date
        /// As in `Reminder`.
        var requesterName: String?
        var requesterPin: String?
    }
}

nonisolated extension HostLayoutSnapshot.Unread {
    static let textLimit = 1000

    /// Each element is read on its own. An unreadable one isn't a loss of the
    /// layout, so it is no reason to set the file aside.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func readable<T: Decodable>(_ key: CodingKeys) -> [T] {
            guard var elements = try? container.nestedUnkeyedContainer(forKey: key) else { return [] }
            var values: [T] = []
            while !elements.isAtEnd {
                // Moves past the element whether or not it can be read.
                guard let element = try? elements.superDecoder() else { break }
                if let value = try? T(from: element) { values.append(value) }
            }
            return values
        }
        bells = readable(.bells)
        reminders = readable(.reminders)
    }

    static func cut(_ text: String?) -> String? {
        text.map { $0.count > textLimit ? String($0.prefix(textLimit)) : $0 }
    }
}

extension HostLayoutSnapshot.Unread {
    /// The unread rows and due Reminders of `windows`, with those of `held`,
    /// for the Tabs and Sessions in `snapshot`; nil when there are none. The
    /// Windows share one Bell Feed and one list of due Reminders.
    @MainActor
    static func capture(windows: [WindowRuntime], held: Self?, in snapshot: HostLayoutSnapshot) -> Self? {
        var unread = Self()
        if let window = windows.first {
            let feed = window.bellFeed
            // A prompt may be gone after the relaunch, and nothing would take its
            // row away. The server's next list makes the row again.
            unread.bells = feed.entries.filter { !$0.seen && $0.tabID != BellFeedEntry.systemID && $0.prompt == nil }
                .map(HostLayoutSnapshot.Bell.init)
            unread.reminders = window.firedReminders.items.filter { !$0.seen }.map(HostLayoutSnapshot.DueReminder.init)
        }
        if let held {
            let bells = Set(unread.bells.map(\.id)), reminders = Set(unread.reminders.map(\.id))
            unread.bells += held.bells.filter { !bells.contains($0.id) }
            unread.reminders += held.reminders.filter { !reminders.contains($0.id) }
        }
        guard !unread.isEmpty else { return nil }
        let sessions = snapshot.restorable.flatMap(\.sessions)
        let sessionIDs = Set(sessions.map(\.id))
        let tabIDs = Set(sessions.flatMap(\.layout.panes).flatMap(\.tabs).map(\.id))
        unread.bells.removeAll { !tabIDs.contains($0.tabID) }
        unread.reminders.removeAll { !sessionIDs.contains($0.sessionID) }
        return unread.isEmpty ? nil : unread
    }
}

extension HostLayoutSnapshot.Bell {
    init(_ entry: BellFeedEntry) {
        self.init(
            id: entry.id,
            tabID: entry.tabID,
            timestamp: entry.timestamp,
            firstOccurrenceAt: entry.firstOccurrenceAt == entry.timestamp ? nil : entry.firstOccurrenceAt,
            message: HostLayoutSnapshot.Unread.cut(entry.message),
            summary: HostLayoutSnapshot.Unread.cut(entry.summary),
            source: entry.source.rawValue,
            repeatCount: entry.repeatCount > 1 ? entry.repeatCount : nil
        )
    }

    /// The unread row, back on its Tab.
    @MainActor
    func entry(in window: WindowRuntime, at location: WindowRuntime.BellLocation) -> BellFeedEntry {
        BellFeedEntry(
            id: id,
            timestamp: timestamp,
            windowID: window.id.value,
            sessionID: location.session.id,
            paneID: location.pane.id,
            tabID: tabID,
            surfaceID: tabID,
            message: message,
            summary: summary,
            // Bounded, since the counts add these up.
            repeatCount: min(max(1, repeatCount ?? 1), 1_000_000),
            firstOccurrenceAt: firstOccurrenceAt,
            source: source.flatMap(BellSource.init(rawValue:))
        )
    }
}

extension HostLayoutSnapshot.DueReminder {
    init(_ fired: FiredReminder) {
        self.init(
            id: fired.id,
            sessionID: fired.sessionID,
            note: HostLayoutSnapshot.Unread.cut(fired.note),
            createdAt: fired.createdAt,
            dueAt: fired.dueAt,
            firedAt: fired.firedAt,
            requesterName: fired.requestedBy?.serverName,
            requesterPin: fired.requestedBy?.pin
        )
    }

    func fired(windowID: UUID) -> FiredReminder {
        FiredReminder(
            id: id,
            sessionID: sessionID,
            windowID: windowID,
            note: note,
            createdAt: createdAt,
            dueAt: dueAt,
            firedAt: firedAt,
            requestedBy: ReminderRequester(storedName: requesterName, pin: requesterPin)
        )
    }
}

extension AppStateStore {
    /// Puts back what waited for the user when the layout was saved, silently:
    /// no banner, sound, decision record or AI summary, since the user was
    /// told once. Runs in `init`, before any view, and before
    /// `restoreReminders(in:)`, whose Reminders came due later and so replace
    /// these. Returns what has no Tab or Session here.
    func restoreUnread(_ unread: HostLayoutSnapshot.Unread) -> HostLayoutSnapshot.Unread {
        var rest = HostLayoutSnapshot.Unread()
        var locations: [UUID: WindowRuntime.BellLocation] = [:]
        var entries: [BellFeedEntry] = []
        for bell in unread.bells {
            guard let window = window(holdingTab: bell.tabID), let location = window.locate(tabID: bell.tabID) else {
                rest.bells.append(bell)
                continue
            }
            locations[bell.tabID] = location
            entries.append(bell.entry(in: window, at: location))
        }
        for entry in bellFeed.restore(entries) {
            guard let location = locations[entry.tabID] else { continue }
            location.tab.unseenBellCount += entry.repeatCount
            location.pane.unseenBellCount += entry.repeatCount
            location.session.unseenBellCount += entry.repeatCount
        }
        for reminder in unread.reminders.sorted(by: { $0.firedAt < $1.firedAt }) {
            guard let window = windowOwning(sessionID: reminder.sessionID) else {
                rest.reminders.append(reminder)
                continue
            }
            firedReminders.record(reminder.fired(windowID: window.id.value))
        }
        return rest
    }
}
