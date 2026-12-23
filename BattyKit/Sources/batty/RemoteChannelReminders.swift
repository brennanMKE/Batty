// RemoteChannelReminders.swift

import BattyChannelCore
import BattyXPCCore
import Foundation

/// Reminders and mute, sent to the Batty showing a remote terminal. Never reads `BATTY_*`.
nonisolated enum RemoteChannelReminder {
    static let withheld = "(set by the user)"

    /// The text as it can be sent: Batty refuses one over its limit, so it is cut here.
    static func text(_ given: String?) -> (text: String?, isCut: Bool) {
        guard let given else { return (nil, false) }
        let clean = ChannelText.clean(given)
        let short = ChannelText.shortened(clean, to: ChannelLimits.reminderText)
        return (short, short != clean)
    }

    /// The local confirmation, with the time zone, since it is printed on another computer.
    static func confirmation(_ answer: ChannelAnswer, isTomorrow: Bool, calendar: Calendar, locale: Locale) -> String? {
        guard case .object(let result)? = answer.result else { return nil }
        if case .bool(let cancelled)? = result["cancelled"] {
            return cancelled ? "Reminder cancelled" : "No Reminder was pending"
        }
        guard case .object(let reminder)? = result["reminder"] else { return nil }
        var text = isTomorrow ? "Reminder set for tomorrow" : "Reminder set"
        if case .string(let dueAt)? = reminder["dueAt"], let date = try? Date.ISO8601FormatStyle().parse(dueAt) {
            let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                .weekday(.abbreviated).month(.abbreviated).day().hour().minute().timeZone()
            text = "Reminder set for \(date.formatted(style))"
        }
        if case .string(let note)? = reminder["note"] { text += " — \(note)" }
        return text
    }

    /// `batty reminder list`'s table without SESSION: there is only one.
    static func table(_ answer: ChannelAnswer) -> [String]? {
        guard case .object(let result)? = answer.result, case .array(let reminders)? = result["reminders"] else { return nil }
        let rows = reminders.compactMap { reminder -> [String]? in
            guard case .object(let fields) = reminder else { return nil }
            func value(_ name: String) -> String? { if case .string(let text)? = fields[name] { text } else { nil } }
            return [value("state") ?? "-", value("id") ?? "-", value("dueAt") ?? "-",
                    fields["noteWithheld"] == .bool(true) ? withheld : value("note") ?? ""]
        }
        guard !rows.isEmpty else { return ["No Reminders."] }
        let all = [["STATE", "ID", "DUE", "NOTE"]] + rows
        let widths = (0..<3).map { column in (all.map { $0[column].count }.max() ?? 0) + 2 }
        return all.map { row in
            (zip(row, widths).map { $0 + String(repeating: " ", count: $1 - $0.count) }.joined() + row[3])
                .trimmingCharacters(in: .whitespaces)
        }
    }
}

extension SessionRemindCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.sessionRemind, [
            "note": RemoteChannelEdit.text(RemoteChannelReminder.text(text ?? note).text),
            "in": RemoteChannelEdit.text(`in`), "tomorrow": RemoteChannelEdit.flag(tomorrow),
            "at": RemoteChannelEdit.text(at), "cancel": RemoteChannelEdit.flag(cancel),
            "session": try RemoteChannelEdit.id(session, option: "session"),
        ].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? {
        RemoteChannelReminder.confirmation(answer, isTomorrow: tomorrow, calendar: .current, locale: .current).map { [$0] }
    }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] {
        // "No Reminder was pending" already says it.
        (cancel ? [] : RemoteChannelEdit.notes(answer, json: json))
            + (RemoteChannelReminder.text(text ?? note).isCut ? ["the text was cut: a Reminder can have \(ChannelLimits.reminderText) characters"] : [])
    }
}

extension ReminderListCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    /// `--self` isn't sent: only this terminal's Session is ever listed.
    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.reminderList, ["session": try RemoteChannelEdit.id(session, option: "session")].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { RemoteChannelReminder.table(answer) }
}

extension ReminderCancelCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.reminderCancel, ["id": .string(id)])
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelEdit.notes(answer, json: json) }
}

extension SessionMuteCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.sessionMute, ["session": try RemoteChannelEdit.id(session, option: "session")].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelEdit.notes(answer, json: json) }
}

extension SessionUnmuteCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.sessionUnmute, ["session": try RemoteChannelEdit.id(session, option: "session")].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelEdit.notes(answer, json: json) }
}
