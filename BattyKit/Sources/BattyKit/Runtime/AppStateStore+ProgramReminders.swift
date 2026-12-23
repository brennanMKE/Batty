// AppStateStore+ProgramReminders.swift

import BattyChannelCore
import BattyXPCCore
import Foundation

/// The Reminder of a remote terminal's Session, for a program in that terminal. A Session has one
/// Reminder, which may be the user's own: the question shows its text, and no answer does.
extension AppStateStore {
    private static let timePassed = "that time has already passed"

    private struct ShownReminder {
        let text: String
        let when: String
    }

    // MARK: - Setting and cancelling

    func prepareReminder(_ remind: ChannelSessionRemind, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        let now = reminderScheduler.now
        let calendar = reminderScheduler.calendar
        let spec: ReminderSpec
        switch remind.action {
        case .cancel:
            return prepareReminderCancel(at: location)
        case .after(let minutes):
            spec = .after(minutes: minutes)
        case .tomorrow(let time):
            spec = time.map { .tomorrow(hour: $0.hour, minute: $0.minute) } ?? tomorrowReminderSpec
        case .today(let time):
            guard let date = ReminderSpec.todayAt(hour: time.hour, minute: time.minute, now: now, calendar: calendar) else { return .invalid("at") }
            guard ReminderSpec.isInstantInRange(date, now: now) else { return .failed(Self.timePassed) }
            spec = .at(date)
        }
        let session = location.session
        let sessionID = session.id
        guard let server = location.tab.remote?.server,
              var reminder = spec.makeReminder(now: now, calendar: calendar, note: remind.text),
              let due = reminder.fireDate(calendar: calendar)
        else { return .failed(Self.timePassed) }
        reminder.requestedBy = ReminderRequester(serverName: ChannelText.clean(server.name), pin: server.pin)

        func answer(_ set: SessionReminder, changed: Bool) -> ChannelJSON? {
            var told = ChannelReminder(id: set.id)
            told.kind = set.topologyPayload(calendar: calendar).kind.rawValue
            told.note = remind.text
            // The user's own setting decides the time of a bare `tomorrow`.
            if remind.action != .tomorrow(time: nil) { told.dueAt = Self.channelDate(due) }
            var edit = ChannelReminderEdit(sessionID: sessionID, changed: changed)
            edit.reminder = told
            return try? ChannelJSON(encoding: edit)
        }

        let pending = session.reminder
        // Only against a Reminder of this server's: with the user's own, a program could try texts.
        if let pending, pending.requestedBy?.pin == server.pin, pending.note == reminder.note, pending.target == reminder.target {
            return .unchanged(answer(pending, changed: false))
        }

        let when = if case .after(let minutes) = spec {
            // The time itself would be another one at every Allow.
            String(localized: "\(Self.shownDuration(minutes: minutes)) after you click Allow")
        } else {
            ReminderFormat.absolute(due, calendar: calendar)
        }
        let new = ShownReminder(text: reminder.displayText(sessionTitle: session.title), when: when)
        return .change(PreparedProgramChange(
            question: RemoteRequestQuestion(
                sessionID: sessionID,
                title: pending == nil
                    ? String(localized: "A program on \(server.name) wants to set a Reminder for this Session")
                    : String(localized: "A program on \(server.name) wants to replace this Session's Reminder"),
                rows: Self.reminderRows(from: pending.map { shown($0, in: session) }, to: new),
                note: String(localized: "It notifies you even if this Session is muted."),
                action: .allow),
            // Allow prepares the change again right before this, so a duration counts from the click.
            perform: { [weak self] finish in
                guard let self, let session = self.session(id: sessionID) else { return finish(.failed(nil)) }
                setReminder(reminder, on: session)
                finish(.ok(answer(reminder, changed: true), message: nil))
            }))
    }

    /// `session remind --cancel`.
    private func prepareReminderCancel(at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        let sessionID = location.session.id
        func answer(cancelled: Bool) -> ChannelJSON? {
            var edit = ChannelReminderEdit(sessionID: sessionID, changed: cancelled)
            edit.cancelled = cancelled
            return try? ChannelJSON(encoding: edit)
        }
        guard let pending = location.session.reminder else { return .unchanged(answer(cancelled: false)) }
        return cancelChange(pending, at: location, answer: answer(cancelled: true))
    }

    /// `reminder cancel`: the Session's pending or due Reminder.
    func prepareReminderCancel(id: UUID, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        let session = location.session
        let sessionID = session.id
        func answer(_ result: ReminderCancelReply.Result) -> ChannelJSON? {
            var edit = ChannelReminderEdit(sessionID: sessionID, changed: true)
            edit.id = id
            edit.result = result.rawValue
            return try? ChannelJSON(encoding: edit)
        }
        if let pending = session.reminder, pending.id == id {
            return cancelChange(pending, at: location, answer: answer(.cancelled))
        }
        guard let fired = firedReminders.item(forSessionID: sessionID), fired.id == id else { return .invalid("id") }
        let old = ShownReminder(text: fired.displayText(sessionTitle: session.title),
                                when: ReminderFormat.absolute(fired.dueAt, calendar: reminderScheduler.calendar))
        return .change(PreparedProgramChange(
            question: RemoteRequestQuestion(
                sessionID: sessionID,
                title: String(localized: "A program on \(location.tab.remote?.server.name ?? "") wants to remove this Session's due Reminder"),
                rows: Self.reminderRows(from: old, to: nil), action: .allow),
            perform: { [weak self] finish in
                guard let self, firedReminders.items.contains(where: { $0.id == id }) else { return finish(.failed(nil)) }
                markFiredReminderDone(id: id)
                finish(.ok(answer(.removed), message: nil))
            }))
    }

    private func cancelChange(
        _ pending: SessionReminder, at location: WindowRuntime.BellLocation, answer: ChannelJSON?
    ) -> ProgramChangePreparation {
        let session = location.session
        let sessionID = session.id
        return .change(PreparedProgramChange(
            question: RemoteRequestQuestion(
                sessionID: sessionID,
                title: String(localized: "A program on \(location.tab.remote?.server.name ?? "") wants to cancel this Session's Reminder"),
                rows: Self.reminderRows(from: shown(pending, in: session), to: nil), action: .allow),
            perform: { [weak self] finish in
                guard let self, cancelReminder(id: pending.id, forSessionID: sessionID) else { return finish(.failed(nil)) }
                finish(.ok(answer, message: nil))
            }))
    }

    private func shown(_ reminder: SessionReminder, in session: SessionRuntime) -> ShownReminder {
        let calendar = reminderScheduler.calendar
        return ShownReminder(
            text: reminder.displayText(sessionTitle: session.title),
            when: reminder.fireDate(calendar: calendar).map { ReminderFormat.absolute($0, calendar: calendar) } ?? "")
    }

    /// Both rows always, also when only one of the two values changes.
    private static func reminderRows(from old: ShownReminder?, to new: ShownReminder?) -> [RemoteRequestQuestion.Row] {
        [
            .init(label: String(localized: "Reminder"), before: old?.text, after: new?.text ?? ""),
            .init(label: String(localized: "When", comment: "When a Reminder comes due"), before: old?.when, after: new?.when ?? ""),
        ]
    }

    private static func shownDuration(minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated))
    }

    // MARK: - Listing

    /// The text only of a Reminder that a program on the asking server set.
    func programReminderList(of session: SessionRuntime, pin: String) -> ChannelReminderList {
        func told(_ id: UUID, state: ReminderListEntry.State, note: String?, by requester: ReminderRequester?) -> ChannelReminder {
            var reminder = ChannelReminder(id: id)
            reminder.sessionID = session.id
            reminder.state = state.rawValue
            if requester?.pin == pin {
                reminder.note = note
            } else {
                reminder.noteWithheld = true
            }
            return reminder
        }
        var reminders: [ChannelReminder] = []
        if let fired = firedReminders.item(forSessionID: session.id) {
            var due = told(fired.id, state: .due, note: fired.note, by: fired.requestedBy)
            due.dueAt = Self.channelDate(fired.dueAt)
            due.read = fired.seen
            reminders.append(due)
        }
        if let reminder = session.reminder {
            let payload = reminder.topologyPayload(calendar: reminderScheduler.calendar)
            var pending = told(reminder.id, state: .pending, note: reminder.note, by: reminder.requestedBy)
            pending.dueAt = payload.dueAt
            pending.kind = payload.kind.rawValue
            reminders.append(pending)
        }
        return ChannelReminderList(reminders: reminders)
    }

    private static func channelDate(_ date: Date) -> String { date.formatted(Date.ISO8601FormatStyle()) }
}
