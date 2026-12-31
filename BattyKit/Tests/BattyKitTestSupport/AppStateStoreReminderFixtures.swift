// AppStateStoreReminderFixtures.swift

import Foundation
@testable import BattyKit

@MainActor
final class SpyReminderNotifier: BellNotifying {
    struct Posted: Equatable {
        let fired: FiredReminder
        let sessionTitle: String
    }

    private(set) var reminders: [Posted] = []
    private(set) var postedIdentifiers: [String] = []
    private(set) var bells: [BellFeedEntry] = []
    /// Pending system requests by identifier, with UN semantics: scheduling
    /// replaces, and an in-app post under the same identifier replaces too.
    private(set) var scheduled: [String: ScheduledReminderNotification] = [:]

    func post(for entry: BellFeedEntry, banner: BellBannerText, playSound: Bool) {
        bells.append(entry)
    }

    func postReminder(_ fired: FiredReminder, projectID: UUID?, sessionTitle: String) {
        let id = ScheduledReminderNotification.identifier(for: fired.id)
        scheduled[id] = nil
        postedIdentifiers.append(id)
        reminders.append(Posted(fired: fired, sessionTitle: sessionTitle))
    }

    func scheduleReminder(_ notification: ScheduledReminderNotification) {
        scheduled[notification.identifier] = notification
    }

    func removeScheduledReminders(ids: [UUID]) {
        for id in ids { scheduled[ScheduledReminderNotification.identifier(for: id)] = nil }
    }

    func removeAllScheduledReminders() {
        scheduled.removeAll()
    }
}
