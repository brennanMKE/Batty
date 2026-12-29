// AppStateStore+Reminders.swift

import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStoreReminders")

extension AppStateStore {
    /// The default for every Tomorrow request that names no time: the
    /// one-click Tomorrow item and `batty session remind --tomorrow`.
    public var tomorrowReminderSpec: ReminderSpec { tomorrowReminderTime.tomorrowSpec }

    func rememberTomorrowReminderTime(_ time: ReminderTime) {
        guard time != tomorrowReminderTime else { return }
        tomorrowReminderTime = time
        SettingsPreference.storeReminderTomorrowTime(time, defaults: preferences)
    }

    /// A commit of the Quick Reminder bar. A Pick Date & Time… instant on
    /// the next calendar day also becomes the remembered Tomorrow time;
    /// the CLI's `remindSessionForXPC` never changes it. Keep and Remove act
    /// only on the Reminder they name, never on one that replaced it.
    @discardableResult
    func commitReminderBar(_ commit: ReminderBarCommit, forSessionID sessionID: UUID) -> ReminderBarOutcome {
        switch commit {
        case .set(let spec, let note, let requestedBy):
            let result = setReminder(spec, note: note, requestedBy: requestedBy, forSessionID: sessionID)
            if result != nil, case .at(let date) = spec {
                let calendar = reminderScheduler.calendar
                if let tomorrow = calendar.date(byAdding: .day, value: 1, to: reminderScheduler.now),
                   calendar.isDate(date, inSameDayAs: tomorrow) {
                    let parts = calendar.dateComponents([.hour, .minute], from: date)
                    rememberTomorrowReminderTime(ReminderTime(hour: parts.hour ?? 0, minute: parts.minute ?? 0))
                }
            }
            return result.map(ReminderBarOutcome.saved) ?? .rejected
        case .keep(let reminderID, let note, let requestedBy):
            if let kept = updateReminderNote(note, requestedBy: requestedBy, reminderID: reminderID, forSessionID: sessionID) {
                return .saved(kept)
            }
            return .reminderGone(fired: remindersFiredThisLaunch.contains(reminderID))
        case .remove(let reminderID):
            if cancelReminder(id: reminderID, forSessionID: sessionID) {
                return .removed
            }
            return .reminderGone(fired: remindersFiredThisLaunch.contains(reminderID))
        }
    }

    /// Changes only the pending Reminder's text: its id, creation time and
    /// due instant stay, and its system request is replaced under the same
    /// identifier. A new text takes `requestedBy` as its requester, nil for
    /// the user's own. Nil, writing nothing, when that Reminder is no longer
    /// pending on the Session.
    @discardableResult
    public func updateReminderNote(
        _ note: String?, requestedBy: ReminderRequester? = nil, reminderID: UUID, forSessionID sessionID: UUID
    ) -> SessionReminder? {
        guard let session = session(id: sessionID), var existing = session.reminder, existing.id == reminderID else {
            logger.notice("updateReminderNote: reminder \(reminderID, privacy: .public) not pending for session \(sessionID, privacy: .public) (pending: \(self.session(id: sessionID)?.reminder?.id.uuidString ?? "none", privacy: .public))")
            return nil
        }
        let note = SessionReminder.normalizedNote(note)
        if note != existing.note { existing.requestedBy = requestedBy }
        existing.note = note
        session.reminder = existing
        reminderScheduler.set(existing, forSessionID: sessionID)
        scheduleSystemReminder(existing, session: session)
        return existing
    }

    /// A notification's Remind Again action.
    func remindAgain(minutes: Int, payload: NotificationTapPayload) {
        guard let sessionID = payload.sessionID else {
            logger.notice("remindAgain: payload names no session; ignoring")
            return
        }
        remindAgain(sessionID: sessionID, reminderID: payload.reminderID, note: payload.note, requestedBy: payload.requestedBy, minutes: minutes)
    }

    /// The Reminders list's Remind Again on one fired Reminder.
    public func remindFiredReminderAgain(id: UUID, minutes: Int) {
        guard let fired = firedReminders.items.first(where: { $0.id == id }) else {
            logger.notice("remindFiredReminderAgain: fired reminder \(id, privacy: .public) is gone; ignoring")
            return
        }
        remindAgain(sessionID: fired.sessionID, reminderID: fired.id, note: fired.note, requestedBy: fired.requestedBy, minutes: minutes)
    }

    /// A new Reminder on the same Session with the same text, `minutes` from
    /// now, which replaces the fired one. Applies only when the Session has no
    /// pending Reminder other than `reminderID`; a newer pending Reminder is
    /// left alone (#0633), and the fired one is only marked read.
    private func remindAgain(sessionID: UUID, reminderID: UUID?, note: String?, requestedBy: ReminderRequester?, minutes: Int) {
        guard let session = session(id: sessionID) else {
            logger.notice("remindAgain: session \(sessionID, privacy: .public) is gone; ignoring")
            return
        }
        if let pending = session.reminder, pending.id != reminderID {
            logger.notice("remindAgain: session \(sessionID, privacy: .public) has a newer pending reminder \(pending.id, privacy: .public); ignoring banner for \(reminderID?.uuidString ?? "nil", privacy: .public)")
            if let reminderID {
                firedReminders.markSeen(id: reminderID)
            } else {
                firedReminders.markSeen(sessionID: sessionID)
            }
            return
        }
        guard setReminder(.after(minutes: minutes), note: note, requestedBy: requestedBy, forSessionID: sessionID) != nil else { return }
        if let reminderID {
            firedReminders.remove(id: reminderID)
        } else {
            firedReminders.remove(sessionID: sessionID)
        }
    }

    /// Sets the Session's Reminder, replacing any it already has: one per
    /// Session, and the edit path. Records nothing fired and posts nothing.
    /// Returns nil when the Session is gone or `spec` is out of bounds.
    @discardableResult
    public func setReminder(
        _ spec: ReminderSpec, note: String? = nil, requestedBy: ReminderRequester? = nil, forSessionID sessionID: UUID
    ) -> SessionReminder? {
        guard let session = session(id: sessionID) else {
            logger.notice("setReminder: session \(sessionID, privacy: .public) not found")
            return nil
        }
        guard var reminder = spec.makeReminder(
            now: reminderScheduler.now,
            calendar: reminderScheduler.calendar,
            note: note
        ) else {
            logger.notice("setReminder: spec out of bounds for session \(sessionID, privacy: .public)")
            return nil
        }
        reminder.requestedBy = requestedBy
        setReminder(reminder, on: session)
        return reminder
    }

    /// Sets this very Reminder, replacing any the Session has.
    func setReminder(_ reminder: SessionReminder, on session: SessionRuntime) {
        let previousID = session.reminder?.id
        session.reminder = reminder
        reminderScheduler.set(reminder, forSessionID: session.id)
        if let previousID, previousID != reminder.id {
            notifier?.removeScheduledReminders(ids: [previousID])
        }
        scheduleSystemReminder(reminder, session: session)
    }

    /// Removes the Session's pending Reminder at once, with no confirmation.
    public func cancelReminder(forSessionID sessionID: UUID) {
        session(id: sessionID)?.reminder = nil
        cancelReminderState(sessionID: sessionID, keepSystemRequest: false)
    }

    /// Cancels the Session's pending Reminder only when it is `reminderID`.
    /// False, cancelling nothing, otherwise.
    @discardableResult
    func cancelReminder(id reminderID: UUID, forSessionID sessionID: UUID) -> Bool {
        guard session(id: sessionID)?.reminder?.id == reminderID else {
            logger.notice("cancelReminder: reminder \(reminderID, privacy: .public) not pending for session \(sessionID, privacy: .public)")
            return false
        }
        cancelReminder(forSessionID: sessionID)
        return true
    }

    /// Cancels the in-app Reminder and, unless `keepSystemRequest`, its
    /// scheduled system request. Reads the id from the scheduler because
    /// `WindowRuntime.removeSession` clears `session.reminder` first.
    func cancelReminderState(sessionID: UUID, keepSystemRequest: Bool) {
        if !keepSystemRequest, let id = reminderScheduler.reminder(forSessionID: sessionID)?.id {
            notifier?.removeScheduledReminders(ids: [id])
        }
        reminderScheduler.cancel(sessionID: sessionID)
    }

    /// Nothing is scheduled with the system under the UI-test manual clock:
    /// a trigger computed from a frozen clock would put real banners in the
    /// test machine's Notification Center.
    private var schedulesSystemReminders: Bool {
        SettingsPreference.resolvedSystemNotifications(defaults: preferences)
            && reminderScheduler.manualClock == nil
    }

    private func scheduleSystemReminder(_ reminder: SessionReminder, session: SessionRuntime) {
        guard let notifier else { return }
        guard reminderScheduler.manualClock == nil else {
            logger.debug("scheduleSystemReminder: manual clock; not scheduling \(reminder.id, privacy: .public)")
            return
        }
        guard SettingsPreference.resolvedSystemNotifications(defaults: preferences) else { return }
        notifier.scheduleReminder(.make(
            reminder: reminder,
            sessionTitle: session.title,
            projectID: session.projectID,
            sessionID: session.id,
            hostPin: session.remoteHome?.server.pin,
            playSound: SettingsPreference.resolvedBellSound(defaults: preferences)
        ))
    }

    /// Called when "Show system notifications" flips. Off removes every
    /// scheduled Reminder request, orphans from earlier launches included;
    /// on schedules every pending Reminder.
    public func systemNotificationsSettingChanged() {
        guard let notifier else { return }
        guard SettingsPreference.resolvedSystemNotifications(defaults: preferences) else {
            notifier.removeAllScheduledReminders()
            return
        }
        for window in windows {
            for session in window.sessions {
                if let reminder = session.reminder {
                    scheduleSystemReminder(reminder, session: session)
                }
            }
        }
    }

    /// Whether a Reminder with this id is still pending in some Session.
    public func isLiveReminder(id: UUID) -> Bool {
        windows.contains { window in
            window.sessions.contains { $0.reminder?.id == id }
        }
    }

    /// Whether a quit leaves pending Reminders scheduled with the system.
    public var remindersStillNotifyAfterQuit: Bool { schedulesSystemReminders }

    /// The `willPresent` decision. A suppressed live delivery means the
    /// system got there before the in-app loop (e.g. App Nap), so the
    /// scheduler is re-evaluated and fires the one banner now. A delivery
    /// for a Reminder already fired in-app this launch is a duplicate.
    func presentNotification(_ payload: NotificationTapPayload) -> Bool {
        let live = payload.reminderID.map { isLiveReminder(id: $0) } ?? false
        let fired = payload.reminderID.map { remindersFiredThisLaunch.contains($0) } ?? false
        let show = ScheduledReminderNotification.shouldPresent(
            payload: payload,
            isLiveReminder: live,
            alreadyFiredInApp: fired,
            systemNotificationsEnabled: SettingsPreference.resolvedSystemNotifications(defaults: preferences)
        )
        if !show && live {
            reminderScheduler.reevaluate()
        }
        return show
    }

    func notificationTapRoute(for payload: NotificationTapPayload) -> NotificationTapRoute {
        if let entryID = payload.entryID, bellFeed.entries.contains(where: { $0.id == entryID }) {
            return .jumpToEntry(entryID)
        }
        if let reminderID = payload.reminderID,
           let sessionID = payload.sessionID ?? sessionID(ofReminder: reminderID), session(id: sessionID) != nil {
            return .openReminderSession(sessionID)
        }
        if let tabID = payload.tabID, window(holdingTab: tabID) != nil {
            return .openTab(tabID)
        }
        if payload.reminderID == nil, let sessionID = payload.sessionID, session(id: sessionID) != nil {
            return .openSession(sessionID)
        }
        if let projectID = payload.projectID, projectStore.project(id: projectID) != nil {
            return .openProject(projectID)
        }
        return .activateOnly
    }

    /// Where the closed Session of a notification was, so that its Project
    /// opens there again. Nil for this Mac.
    func hostOfReminder(_ payload: NotificationTapPayload) -> RemoteServerRef? {
        payload.hostPin.map { pin in remoteServerDirectory.servers.first { $0.pin == pin } ?? RemoteServerRef(pin: pin, savedName: nil) }
    }

    /// For a banner scheduled by a Batty that didn't put the Session's id in
    /// it: the Session of the pending or fired Reminder with this id.
    private func sessionID(ofReminder id: UUID) -> UUID? {
        firedReminders.items.first { $0.id == id }?.sessionID
            ?? windows.lazy.flatMap(\.sessions).first { $0.reminder?.id == id }?.id
    }

    /// A tap on any Batty notification. Batty itself is activated by the
    /// notifier delegate.
    public func handleNotificationTap(_ payload: NotificationTapPayload) {
        if case .remindAgain(let minutes) = payload.action {
            remindAgain(minutes: minutes, payload: payload)
            return
        }
        switch notificationTapRoute(for: payload) {
        case .jumpToEntry(let id):
            guard let entry = bellFeed.entries.first(where: { $0.id == id }) else { return }
            markBellSeen(id: id)
            jumpToBellEntry(entry)
        case .openReminderSession(let sessionID), .openSession(let sessionID):
            openReminderSession(sessionID: sessionID)
        case .openTab(let tabID):
            guard let window = window(holdingTab: tabID), let location = window.locate(tabID: tabID) else { return }
            window.jumpToTab(sessionID: location.session.id, tabID: tabID)
            window.noteUserSelection()
            activateWindow(window)
        case .openProject(let id):
            guard let project = projectStore.project(id: id) else { return }
            ProjectOpenPresenter.open(id: id, mode: .focusExistingOrOpen, onServer: hostOfReminder(payload).map { ProjectServerChoice.remote(for: project, on: $0) }, in: self)
        case .activateOnly:
            if let reminderID = payload.reminderID {
                let why = payload.projectID == nil ? "no project" : "project gone"
                logger.notice("handleNotificationTap: reminder \(reminderID, privacy: .public) has no live Session (\(why, privacy: .public)); activating only")
            } else if payload.entryID != nil {
                logger.notice("handleNotificationTap: the row, its Tab and its Session are gone; activating only")
            }
        }
    }

    /// Builds the system notifier once, wired to this store. Called from the
    /// app delegate before launch finishes; a no-op when a notifier (e.g. a
    /// test spy) is already set.
    public func installNotifier() {
        guard notifier == nil else { return }
        let notifier = BellNotifier(
            onTap: { [weak self] payload in self?.handleNotificationTap(payload) },
            presentation: { [weak self] payload in self?.presentNotification(payload) ?? true }
        )
        self.notifier = notifier
        notifier.ensureAuthorization()
    }

    public enum SessionRemindOutcome: Equatable {
        case set(SessionReminder, sessionID: UUID)
        /// The Reminder that was pending, nil when none was.
        case cancelled(SessionReminder?, sessionID: UUID)
        case unknownSession
        case noSessionToTarget
        case invalidSpec
    }

    /// The `sessionRemind` XPC verb. Always a fresh `setReminder` (never
    /// the remembered-time write); cancel is idempotent.
    public func remindSessionForXPC(_ request: SessionRemindRequest) -> SessionRemindOutcome {
        guard let sessionID = request.sessionID ?? focusedSessionIDFallback() else {
            return .noSessionToTarget
        }
        guard session(id: sessionID) != nil else { return .unknownSession }
        let spec: ReminderSpec
        switch request.action {
        case .cancel:
            let pending = session(id: sessionID)?.reminder
            cancelReminder(forSessionID: sessionID)
            return .cancelled(pending, sessionID: sessionID)
        case .after(let minutes):
            spec = .after(minutes: minutes)
        case .tomorrow(nil):
            spec = tomorrowReminderSpec
        case .tomorrow(let time?):
            spec = .tomorrow(hour: time.hour, minute: time.minute)
        case .today(let time):
            guard let date = ReminderSpec.todayAt(
                hour: time.hour, minute: time.minute,
                now: reminderScheduler.now, calendar: reminderScheduler.calendar)
            else { return .invalidSpec }
            spec = .at(date)
        }
        guard spec.isValid, let reminder = setReminder(spec, note: request.note, forSessionID: sessionID) else {
            return .invalidSpec
        }
        return .set(reminder, sessionID: sessionID)
    }

    /// Pending Reminders across every window, for the quit confirmation.
    public var pendingReminderCount: Int {
        windows.reduce(0) { acc, window in
            acc + window.sessions.filter { $0.reminder != nil }.count
        }
    }

    /// Pending Reminders on Sessions the terminal layout snapshot can't keep
    /// (no terminal or restorable view Pane), so a quit with Keep terminals
    /// running loses them.
    public var pendingRemindersNotRestored: Int {
        windows.reduce(0) { acc, window in
            acc + window.sessions.filter { $0.reminder != nil && !HostLayoutSnapshot.keepsSession($0) }.count
        }
    }

    /// The scheduler's `onFire`. Resolves the owning Window and Session now,
    /// not when the Reminder was set. Records an unread fired Reminder even
    /// when the Session is selected and Batty is frontmost: one per Session,
    /// so a newer firing replaces the older one. Nothing goes to the Bell
    /// Feed and no unseen-bell counter moves. The notification is posted
    /// whatever the Session's mute setting, but not when the app-wide "Show
    /// system notifications" setting is off.
    func fireReminder(_ firing: ReminderFiring) {
        guard let window = windowOwning(sessionID: firing.sessionID),
              let session = window.sessions.first(where: { $0.id == firing.sessionID })
        else {
            logger.notice("fireReminder: session \(firing.sessionID, privacy: .public) is gone; dropping")
            return
        }
        if session.reminder?.id == firing.reminder.id {
            session.reminder = nil
        }
        let fired = recordFiredReminder(firing.reminder, dueAt: firing.dueDate, session: session, window: window)
        remindersFiredThisLaunch.insert(firing.reminder.id)
        notifier?.removeScheduledReminders(ids: [firing.reminder.id])
        if SettingsPreference.resolvedSystemNotifications(defaults: preferences) {
            notifier?.postReminder(
                fired,
                projectID: session.projectID,
                sessionTitle: session.title
            )
        }
    }

    @discardableResult
    private func recordFiredReminder(_ reminder: SessionReminder, dueAt: Date, session: SessionRuntime, window: WindowRuntime) -> FiredReminder {
        let fired = FiredReminder(
            id: reminder.id,
            sessionID: session.id,
            windowID: window.id.value,
            note: reminder.note,
            createdAt: reminder.createdAt,
            dueAt: dueAt,
            firedAt: reminderScheduler.now,
            seen: false,
            requestedBy: reminder.requestedBy,
            hostPin: session.remoteHome?.server.pin
        )
        firedReminders.record(fired)
        return fired
    }

    /// Reminders restored from the terminal layout snapshot (#0808). One not
    /// yet due goes back on the scheduler with its id; its system request has
    /// stayed pending with macOS, so it is not scheduled again. One that came
    /// due while Batty was gone is recorded as a late fired Reminder at once
    /// and posts nothing: with system notifications on macOS already
    /// delivered it, and with them off no Reminder posts. Its system request
    /// is left alone and it is not marked fired this launch, so a delivery
    /// still in flight shows once rather than not at all.
    func restoreReminders(in windows: [WindowRuntime]) {
        var restored = 0
        var late = 0
        var dropped = 0
        let now = reminderScheduler.now
        for window in windows {
            for session in window.sessions {
                guard let reminder = session.reminder else { continue }
                guard let due = reminder.fireDate(calendar: reminderScheduler.calendar) else {
                    session.reminder = nil
                    dropped += 1
                    continue
                }
                if due > now {
                    reminderScheduler.set(reminder, forSessionID: session.id)
                    restored += 1
                } else {
                    session.reminder = nil
                    recordFiredReminder(reminder, dueAt: due, session: session, window: window)
                    late += 1
                }
            }
        }
        logger.info("restoreReminders: restored=\(restored, privacy: .public) late=\(late, privacy: .public) dropped=\(dropped, privacy: .public)")
    }

    // MARK: - Fired Reminders list

    /// Mark All Read. Never touches the Bell Feed.
    public func markAllRemindersRead() {
        firedReminders.markAllSeen()
    }

    /// Clear Read: removes read fired Reminders only, never a pending one.
    public func clearReadReminders() {
        firedReminders.removeReadEntries()
    }

    /// Done on one fired Reminder.
    public func markFiredReminderDone(id: UUID) {
        firedReminders.remove(id: id)
    }

    /// Visits the Session as the user left it and brings its Window forward,
    /// from the Dock too. Event-origin only (a notification tap or a list
    /// click): `activateWindow` changes the responder chain.
    public func openReminderSession(sessionID: UUID) {
        guard let window = windowOwning(sessionID: sessionID) else {
            logger.notice("openReminderSession: session \(sessionID, privacy: .public) is gone")
            return
        }
        window.jumpToReminderSession(sessionID)
        activateWindow(window)
    }
}
