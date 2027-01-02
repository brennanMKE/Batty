// BellNotifier.swift

import AppKit
import Foundation
import UserNotifications
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "BellNotifier")

@MainActor
public protocol BellNotifying: AnyObject {
    /// `playSound` gates the request-level side of sound on top of the
    /// app-wide "Play sound" setting (`SettingsPreference.resolvedBellSound()`),
    /// which `post` still consults — `playSound: true` (bells, OSC 9/777)
    /// preserves the pre-#0284 behavior of "sound iff the toggle is on";
    /// `false` (CLI `notify` without `--sound`) suppresses sound for this
    /// call regardless of the toggle. Never the other way around: a caller
    /// cannot force sound past a disabled toggle.
    func post(for entry: BellFeedEntry, banner: BellBannerText, playSound: Bool)

    /// Takes back the banners `post` sent for these Bell Feed rows, from
    /// Notification Center too.
    func withdraw(entryIDs: [UUID])

    /// Posts a system notification not tied to a real Terminal Session: the
    /// memory-footprint warning (#0290), or a server's permission prompt whose
    /// terminal has no Tab here. Only with Batty in the background. `identifier`
    /// should be the paired Bell Feed entry's id so a tap routes through the
    /// same tap path as every other notification.
    func postWithoutTab(title: String, body: String, identifier: String)

    /// Posts one notification for several Tabs that rang while Batty was
    /// closed. A tap opens `newest`. `withdraw(entryIDs:)` takes it back by `id`.
    func postMissedSummary(_ body: String, newest: BellFeedEntry, id: UUID)

    /// Posts the system notification for a Session Reminder that came due,
    /// under `ScheduledReminderNotification.identifier(for: reminderID)` so
    /// it replaces the Reminder's scheduled request. `userInfo` carries the
    /// Reminder and Session ids, so a tap opens the Session.
    func postReminder(_ fired: FiredReminder, projectID: UUID?, sessionTitle: String)

    /// Schedules (or replaces) a pending Reminder's request with the system,
    /// so it still notifies after Batty quits.
    func scheduleReminder(_ notification: ScheduledReminderNotification)
    func removeScheduledReminders(ids: [UUID])
    /// Removes every pending Reminder request, including ones left by an
    /// earlier launch.
    func removeAllScheduledReminders()
}

extension BellNotifying {
    /// Default no-op so test doubles that only exercise `post(for:...)`
    /// don't need updating for a path most of them don't touch.
    public func withdraw(entryIDs: [UUID]) {}
    public func postWithoutTab(title: String, body: String, identifier: String) {}
    public func postMissedSummary(_ body: String, newest: BellFeedEntry, id: UUID) {}
    public func postReminder(_ fired: FiredReminder, projectID: UUID?, sessionTitle: String) {}
    public func scheduleReminder(_ notification: ScheduledReminderNotification) {}
    public func removeScheduledReminders(ids: [UUID]) {}
    public func removeAllScheduledReminders() {}
}

@MainActor
public final class BellNotifier: BellNotifying {
    nonisolated public static let entryIdUserInfoKey = "co.sstools.Batty.bellEntryID"

    private let center: UNUserNotificationCenter
    private let delegate: BellNotifierDelegate
    private var hasRequestedAuthorization: Bool = false
    private var authorizationGranted: Bool = false

    public init(
        center: UNUserNotificationCenter = .current(),
        onTap: @escaping @MainActor (NotificationTapPayload) -> Void = { _ in },
        presentation: @escaping @MainActor (NotificationTapPayload) -> Bool = { _ in true }
    ) {
        self.center = center
        self.delegate = BellNotifierDelegate(onTap: onTap, presentation: presentation)
        center.delegate = delegate
        center.setNotificationCategories(ReminderNotification.categories())
    }

    public func ensureAuthorization() {
        guard !hasRequestedAuthorization else { return }
        hasRequestedAuthorization = true
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            Task { @MainActor in
                self?.authorizationGranted = granted
            }
        }
    }

    /// #0297: `BellDecisionRecord.outcome` mirrors these two gates (and the
    /// nil-notifier / session-mute gates in `AppStateStore.postNotification`)
    /// by construction, not by sharing this method's implementation — only
    /// `evaluateShouldPost` below is actually shared. Adding a gate here
    /// (an `authorizationGranted` check is the obvious future candidate)
    /// without a matching case in `BellDecisionRecord.outcome` makes the
    /// #0297 decision history silently claim `outcome=submitted` for a
    /// bell this method actually suppressed. Update both in lockstep.
    public func post(for entry: BellFeedEntry, banner: BellBannerText, playSound: Bool = true) {
        guard SettingsPreference.resolvedSystemNotifications() else { return }
        guard shouldPost(for: entry) else { return }
        let content = UNMutableNotificationContent()
        content.title = banner.title
        content.subtitle = banner.subtitle
        content.body = banner.body
        if playSound && SettingsPreference.resolvedBellSound() {
            content.sound = .default
        }
        content.userInfo = Self.bellUserInfo(for: entry)

        let request = UNNotificationRequest(
            identifier: entry.id.uuidString,
            content: content,
            trigger: nil
        )
        center.add(request, withCompletionHandler: nil)
    }

    public func withdraw(entryIDs: [UUID]) {
        let ids = entryIDs.map(\.uuidString)
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    /// The Session's and Tab's ids let a click still find them once the row
    /// has left the Bell Feed, or after a relaunch that kept the terminals.
    static func bellUserInfo(for entry: BellFeedEntry) -> [String: String] {
        [
            entryIdUserInfoKey: entry.id.uuidString,
            ScheduledReminderNotification.sessionIDUserInfoKey: entry.sessionID.uuidString,
            ScheduledReminderNotification.tabIDUserInfoKey: entry.tabID.uuidString,
        ]
    }

    private func shouldPost(for entry: BellFeedEntry) -> Bool {
        Self.evaluateShouldPost(isBattyActive: NSApplication.shared.isActive, entrySeen: entry.seen)
    }

    /// Pure form of `shouldPost(for:)`'s gate, factored out for #0297: the
    /// bell-decision log needs to report this exact gate's verdict without
    /// duplicating the logic (and risking it drifting from the real
    /// decision). `isActive`/`entry.seen` are the only two inputs the
    /// instance method reads, so this is a straight extraction, not a
    /// behavior change. `AppStateStore.routeRealTabBell` uses the same
    /// function as one of its two drop conditions (the other is Session
    /// mute), so adding an input changes both.
    static func evaluateShouldPost(isBattyActive: Bool, entrySeen: Bool) -> Bool {
        if !isBattyActive { return true }
        return !entrySeen
    }

    /// Unlike `post(for:...)`, this fires only when Batty isn't frontmost —
    /// the Bell Feed entry (a `record()` call the caller makes alongside
    /// this) is the primary, always-visible warning surface (the unseen dot
    /// on the Bell Feed toolbar item); the system notification is the extra
    /// nudge for when the user isn't looking at the app at all. Firing it
    /// while Batty is active would duplicate a warning the user can already
    /// see.
    public func postWithoutTab(title: String, body: String, identifier: String) {
        postFromBatty(title: title, body: body, identifier: identifier, userInfo: [Self.entryIdUserInfoKey: identifier])
    }

    /// Only with Batty in the background, like the footprint warning: in front,
    /// the rows and badges are in view.
    public func postMissedSummary(_ body: String, newest: BellFeedEntry, id: UUID) {
        postFromBatty(title: "Batty", body: body, identifier: id.uuidString, userInfo: Self.bellUserInfo(for: newest))
    }

    private func postFromBatty(title: String, body: String, identifier: String, userInfo: [String: String]) {
        guard SettingsPreference.resolvedSystemNotifications() else { return }
        guard !NSApplication.shared.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if SettingsPreference.resolvedBellSound() {
            content.sound = .default
        }
        content.userInfo = userInfo
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.add(request, withCompletionHandler: nil)
    }

    /// The "Show system notifications" setting is checked by the caller
    /// (`AppStateStore.fireReminder`, against the store's own
    /// `preferences`); "Play sound" is applied here. Per-Session mute and the
    /// frontmost-and-seen suppression `post(for:...)` applies do not apply:
    /// a Reminder is something the user set on purpose, and it is always
    /// unread when posted. Not recorded in `BellDecisionHistory`,
    /// which logs the terminal-bell gates (`BellTriggerKind`) a Reminder
    /// never passes through.
    public func postReminder(_ fired: FiredReminder, projectID: UUID?, sessionTitle: String) {
        let content = Self.reminderContent(fired: fired, projectID: projectID, sessionTitle: sessionTitle)
        if SettingsPreference.resolvedBellSound() {
            content.sound = .default
        }
        let request = UNNotificationRequest(
            identifier: ScheduledReminderNotification.identifier(for: fired.id),
            content: content,
            trigger: nil
        )
        center.add(request, withCompletionHandler: nil)
    }

    public func scheduleReminder(_ notification: ScheduledReminderNotification) {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.subtitle = notification.subtitle
        content.body = notification.body
        content.categoryIdentifier = notification.categoryIdentifier
        if notification.playSound {
            content.sound = .default
        }
        content.userInfo = notification.userInfo
        let trigger = UNCalendarNotificationTrigger(dateMatching: notification.dateComponents, repeats: false)
        let request = UNNotificationRequest(identifier: notification.identifier, content: content, trigger: trigger)
        let id = notification.identifier
        center.add(request) { error in
            if let error {
                logger.notice("scheduleReminder \(id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    public func removeScheduledReminders(ids: [UUID]) {
        guard !ids.isEmpty else { return }
        center.removePendingNotificationRequests(
            withIdentifiers: ids.map(ScheduledReminderNotification.identifier(for:))
        )
    }

    public func removeAllScheduledReminders() {
        let center = self.center
        center.getPendingNotificationRequests { requests in
            let ids = requests.map(\.identifier).filter { $0.hasPrefix(ScheduledReminderNotification.identifierPrefix) }
            if !ids.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: ids)
            }
        }
    }

    /// The in-app Reminder post's content, without sound: title, subtitle,
    /// body, the in-app category (Open Session and both Remind Again
    /// actions) and userInfo.
    static func reminderContent(
        fired: FiredReminder,
        projectID: UUID?,
        sessionTitle: String
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        let text = ReminderNotification.content(
            note: fired.note,
            sessionTitle: sessionTitle,
            setAt: fired.createdAt,
            dueAt: fired.dueAt,
            deliveredAt: fired.firedAt,
            requestedBy: fired.requestedBy)
        content.title = text.title
        content.subtitle = text.subtitle
        content.body = text.body
        content.categoryIdentifier = ReminderNotification.inAppCategory
        content.userInfo = reminderUserInfo(fired: fired, projectID: projectID)
        return content
    }

    /// The in-app Reminder post's userInfo. It carries the Session id and
    /// the text so Remind Again still works after the fired Reminder is
    /// gone. No Bell Feed entry id: a fired Reminder has no Feed row.
    static func reminderUserInfo(fired: FiredReminder, projectID: UUID?) -> [String: String] {
        var info: [String: String] = [
            ScheduledReminderNotification.reminderIDUserInfoKey: fired.id.uuidString,
            ScheduledReminderNotification.sessionIDUserInfoKey: fired.sessionID.uuidString,
        ]
        if let projectID {
            info[ScheduledReminderNotification.projectIDUserInfoKey] = projectID.uuidString
        }
        info[ScheduledReminderNotification.hostPinUserInfoKey] = fired.hostPin
        if let note = fired.note {
            info[ScheduledReminderNotification.noteUserInfoKey] = note
        }
        if let requester = fired.requestedBy {
            info[ScheduledReminderNotification.requesterNameUserInfoKey] = requester.serverName
            info[ScheduledReminderNotification.requesterPinUserInfoKey] = requester.pin
        }
        return info
    }
}

private final class BellNotifierDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    let onTap: @MainActor (NotificationTapPayload) -> Void
    let presentation: @MainActor (NotificationTapPayload) -> Bool

    init(
        onTap: @escaping @MainActor (NotificationTapPayload) -> Void,
        presentation: @escaping @MainActor (NotificationTapPayload) -> Bool
    ) {
        self.onTap = onTap
        self.presentation = presentation
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let payload = NotificationTapPayload(userInfo: notification.request.content.userInfo)
        let presentation = self.presentation
        nonisolated(unsafe) let completion = completionHandler
        DispatchQueue.main.async {
            let show = MainActor.assumeIsolated { presentation(payload) }
            completion(show ? [.banner, .sound] : [])
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let payload = NotificationTapPayload(
            userInfo: response.notification.request.content.userInfo,
            actionIdentifier: response.actionIdentifier)
        if payload.entryID == nil, payload.reminderID == nil, payload.projectID == nil {
            logger.notice("didReceive: notification carries no recognizable userInfo; activating only")
        }
        let activates: Bool
        if case .remindAgain = payload.action { activates = false } else { activates = true }
        let handler = onTap
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                handler(payload)
                if activates {
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
        completionHandler()
    }
}
