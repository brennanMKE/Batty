// ProgramReminderTests.swift

@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import GatewayProtocol
import Testing

/// `session.remind` and `reminder.cancel` from a program in a remote terminal.
@MainActor
struct ProgramReminderTests {
    private let f = ProgramChangeFixture()
    private let tab: TabRuntime
    private let mine: SessionRuntime
    private let other: SessionRuntime
    private let store: AppStateStore

    /// The requesting Tab's Session isn't the selected one. It is Wednesday, October 14, 15:00.
    init() {
        tab = f.remoteTab()
        mine = f.session([f.localTab(), tab])
        other = f.session([f.localTab()], title: "Other")
        store = f.store([other, mine], notifies: true)
        store.windows[0].selectedSessionID = other.id
        store.rememberTomorrowReminderTime(ReminderTime(hour: 8, minute: 5))
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int) -> Date { ReminderFixture.date(2026, 10, day, hour, minute) }

    @discardableResult
    private func remind(_ args: [String: ChannelJSON]) throws -> ChannelAnswer { try f.answer(.sessionRemind, args, from: tab, to: store) }

    /// One of the user's own, with nothing in it that a program's would have.
    private func setMine(_ note: String? = "call the bank") throws -> SessionReminder {
        try #require(store.setReminder(.tomorrow(hour: 17, minute: 30), note: note, forSessionID: mine.id))
    }

    private func edit() throws -> ChannelReminderEdit {
        try #require(f.answers.last?.result(as: ChannelReminderEdit.self))
    }

    private func pass(_ minutes: Int) async { _ = await f.reminderClock.advance(by: .seconds(minutes * 60)) }

    // MARK: - Setting

    @Test func setsItOnTheRequestingSessionOnly() throws {
        let theirs = store.setReminder(.after(minutes: 50), note: "theirs", forSessionID: other.id)
        try remind(["text": .string("check the build"), "tomorrow": .bool(true), "at": .string("17:30")])
        let reminder = try #require(mine.reminder)
        #expect(reminder.note == "check the build")
        #expect(reminder.fireDate(calendar: ReminderFixture.calendar()) == date(15, 17, 30))
        #expect(reminder.requestedBy == ReminderRequester(serverName: "cameron", pin: "PIN-THIS"))
        #expect(store.reminderScheduler.reminder(forSessionID: mine.id) == reminder)
        #expect(f.notifier.scheduled[ScheduledReminderNotification.identifier(for: reminder.id)]?.title == "Reminder from a program on cameron")
        #expect(other.reminder == theirs)
        #expect(store.windows[0].selectedSessionID == other.id)
        #expect(f.answers.map(\.result) == [.object([
            "sessionID": .string(mine.id.uuidString), "changed": .bool(true),
            "reminder": .object(["id": .string(reminder.id.uuidString), "kind": .string("tomorrow"),
                                 "note": .string("check the build"), "dueAt": .string("2026-10-16T00:30:00Z")]),
        ])])
    }

    /// As a local `batty` does. Nothing tells the program what it replaced.
    @Test func aReminderReplacesTheUsersAndTellsNothingOfIt() throws {
        let own = try setMine()
        try remind(["text": .string("check the build"), "at": .string("18:15")])
        let reminder = try #require(mine.reminder)
        #expect(reminder.id != own.id && reminder.note == "check the build" && reminder.requestedBy != nil)
        #expect(reminder.target == .instant(date(14, 18, 15)))
        #expect(f.notifier.scheduled.count == 1 && f.notifier.scheduled[ScheduledReminderNotification.identifier(for: own.id)] == nil)
        #expect(try edit().reminder?.kind == "instant")
        let bytes = String(decoding: try #require(f.bytes.last), as: UTF8.self)
        #expect(!bytes.contains("bank") && !bytes.contains(own.id.uuidString))
    }

    @Test func aReminderWithoutTextNamesTheSession() throws {
        try remind(["in": .string("30m")])
        let reminder = try #require(mine.reminder)
        #expect(reminder.note == nil && reminder.requestedBy != nil)
        #expect(f.notifier.scheduled.values.first?.body == "Come back to Client work")
        #expect(try edit().reminder?.note == nil)
    }

    @Test func aDurationCountsFromTheRequest() async throws {
        await pass(40)
        try remind(["text": .string("check the build"), "in": .string("30m")])
        await pass(5)
        #expect(mine.reminder?.target == .instant(date(14, 16, 10)))
        #expect(mine.reminder?.createdAt == date(14, 15, 40))
        #expect(try edit().reminder?.dueAt == "2026-10-14T23:10:00Z")
    }

    /// The server's clock and zone play no part.
    @Test func aClockTimeIsThisMacs() throws {
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let there = f.remoteTab()
        let session = f.session([there])
        // Thursday, October 15, 07:00 there.
        let store = f.store([session], zone: tokyo)
        _ = try f.answer(.sessionRemind, ["at": .string("17:30")], from: there, to: store)
        let due = ReminderFixture.date(2026, 10, 15, 17, 30, in: tokyo)
        #expect(session.reminder?.target == .instant(due))
    }

    @Test func aTimeThatPassedFails() throws {
        let own = try setMine()
        for time in ["14:59", "15:00", "0:00"] {
            let answer = try f.answer(.sessionRemind, ["at": .string(time)], from: tab, to: store)
            #expect(answer.status == .failed && answer.message == "that time has already passed" && answer.result == nil, "\(time)")
        }
        #expect(mine.reminder == own)
    }

    @Test func theSameReminderAgainChangesNothing() throws {
        for args in [["text": .string("check the build"), "at": .string("17:30")],
                     ["note": .string("check the build"), "tomorrow": .bool(true), "at": .string("6:45")]] as [[String: ChannelJSON]] {
            try remind(args)
            #expect(try edit().changed)
            let set = try #require(mine.reminder)
            try remind(args)
            #expect(try edit().changed == false)
            #expect(try edit().reminder?.id == set.id)
            #expect(mine.reminder == set)
        }
    }

    /// `changed` false would tell a program that it guessed the text.
    @Test func anEqualReminderOfSomebodyElseIsReplaced() throws {
        let args: [String: ChannelJSON] = ["text": .string("call the bank"), "tomorrow": .bool(true), "at": .string("17:30")]
        let own = try setMine()
        try remind(args)
        #expect(try edit().changed)
        #expect(mine.reminder?.id != own.id && mine.reminder?.requestedBy?.pin == "PIN-THIS")

        // Nor is one that a program on another server set.
        let elsewhere = ReminderRequester(serverName: "gordon", pin: "PIN-OTHER")
        _ = store.setReminder(.tomorrow(hour: 17, minute: 30), note: "call the bank", requestedBy: elsewhere, forSessionID: mine.id)
        try remind(args)
        #expect(try edit().changed)
        #expect(mine.reminder?.requestedBy?.pin == "PIN-THIS")
    }

    @Test func theUsersTomorrowTimeIsNotTold() throws {
        try remind(["text": .string("check the build"), "tomorrow": .bool(true)])
        #expect(mine.reminder?.fireDate(calendar: ReminderFixture.calendar()) == date(15, 8, 5))
        let told = try #require(try edit().reminder)
        #expect(told.dueAt == nil && told.kind == "tomorrow" && told.note == "check the build")
        #expect(store.tomorrowReminderTime == ReminderTime(hour: 8, minute: 5))
    }

    @Test func aHostileTextIsOneCleanLine() throws {
        try remind(["text": .string("check\n\u{1B}[31mthe\u{202E} build\u{200B}"), "in": .string("30m")])
        #expect(mine.reminder?.note == "check [31mthe build")
    }

    // MARK: - Cancelling

    @Test func cancelWithNothingPendingChangesNothing() throws {
        _ = store.setReminder(.after(minutes: 50), note: "theirs", forSessionID: other.id)
        let answer = try f.answer(.sessionRemind, ["cancel": .bool(true)], from: tab, to: store)
        #expect(answer.result == .object(["sessionID": .string(mine.id.uuidString), "changed": .bool(false), "cancelled": .bool(false)]))
        #expect(other.reminder?.note == "theirs")
    }

    @Test func cancelNeverTellsTheText() throws {
        _ = try setMine()
        try remind(["cancel": .bool(true)])
        #expect(mine.reminder == nil && f.notifier.scheduled.isEmpty)
        #expect(f.answers.last?.result == .object(["sessionID": .string(mine.id.uuidString), "changed": .bool(true), "cancelled": .bool(true)]))
    }

    @Test func cancelByIDTakesPendingAndDue() throws {
        let own = try setMine()
        _ = try f.answer(.reminderCancel, ["id": .string(own.id.uuidString)], from: tab, to: store)
        #expect(mine.reminder == nil)
        #expect(f.answers.last?.result == .object(["sessionID": .string(mine.id.uuidString), "changed": .bool(true),
                                                   "id": .string(own.id.uuidString), "result": .string("cancelled")]))

        let due = try setMine("water the plants")
        store.fireReminder(ReminderFiring(sessionID: mine.id, reminder: due, dueDate: date(15, 17, 30)))
        #expect(store.firedReminders.item(forSessionID: mine.id) != nil)
        _ = try f.answer(.reminderCancel, ["id": .string(due.id.uuidString)], from: tab, to: store)
        #expect(store.firedReminders.item(forSessionID: mine.id) == nil)
        #expect(try edit().result == "removed")
        #expect(!f.bytes.contains { String(decoding: $0, as: UTF8.self).contains("plants") })
    }

    @Test func anotherSessionsReminderIsInvalid() throws {
        let pending = try #require(store.setReminder(.after(minutes: 50), note: "theirs", forSessionID: other.id))
        store.fireReminder(ReminderFiring(sessionID: other.id, reminder: pending, dueDate: date(14, 15, 50)))
        let theirs = try #require(store.setReminder(.after(minutes: 60), note: "theirs too", forSessionID: other.id))
        _ = try setMine()
        for id in [pending.id, theirs.id, UUID()] {
            let answer = try f.answer(.reminderCancel, ["id": .string(id.uuidString)], from: tab, to: store)
            #expect(answer.status == .invalid && answer.field == "id" && answer.message == nil)
        }
        for id in [other.id, UUID()] {
            let answer = try f.answer(.sessionRemind, ["cancel": .bool(true), "session": .string(id.uuidString)], from: tab, to: store)
            #expect(answer.status == .invalid && answer.field == "session")
        }
        #expect(other.reminder == theirs && store.firedReminders.items.count == 1 && mine.reminder != nil)
    }
}

/// `reminder.list` from a program in a remote terminal.
@MainActor
struct ProgramReminderListTests {
    private let f = ProgramChangeFixture()
    private let tab: TabRuntime
    private let mine: SessionRuntime
    private let other: SessionRuntime
    private let store: AppStateStore

    init() {
        tab = f.remoteTab()
        mine = f.session([tab])
        other = f.session([f.localTab()], title: "Other")
        store = f.store([other, mine])
        store.windows[0].selectedSessionID = other.id
    }

    private func set(_ note: String?, by requester: ReminderRequester? = nil, on session: SessionRuntime? = nil) throws -> SessionReminder {
        try #require(store.setReminder(.after(minutes: 30), note: note, requestedBy: requester, forSessionID: (session ?? mine).id))
    }

    private func fire(_ reminder: SessionReminder, on session: SessionRuntime) {
        store.fireReminder(ReminderFiring(sessionID: session.id, reminder: reminder, dueDate: ReminderFixture.date(2026, 10, 14, 15, 30)))
    }

    private func list() throws -> [ChannelReminder] {
        let answer = try f.answer(.reminderList, [:], from: tab, to: store)
        return try #require(answer.result(as: ChannelReminderList.self)).reminders
    }

    private let cameron = ReminderRequester(serverName: "cameron", pin: "PIN-THIS")

    @Test func onlyThisSessionsAreListed() throws {
        #expect(try list().isEmpty)
        fire(try set("their due one", on: other), on: other)
        _ = try set("their next one", on: other)
        #expect(try list().isEmpty)
        let due = try set("due")
        fire(due, on: mine)
        store.firedReminders.markSeen(id: due.id)
        let pending = try set("pending")
        let reminders = try list()
        #expect(reminders.map(\.id) == [due.id, pending.id])
        #expect(reminders.map(\.state) == ["due", "pending"])
        #expect(reminders.map(\.read) == [true, nil])
        #expect(reminders.map(\.kind) == [nil, "instant"])
        #expect(reminders.map(\.dueAt) == ["2026-10-14T22:30:00Z", "2026-10-14T22:30:00Z"])
        #expect(reminders.allSatisfy { $0.sessionID == mine.id })
        #expect(try f.answer(.reminderList, ["session": .string(other.id.uuidString)], from: tab, to: store).field == "session")
    }

    @Test func theUsersTextIsWithheld() throws {
        fire(try set("call the bank"), on: mine)
        _ = try set("water the plants")
        #expect(try list().allSatisfy { $0.note == nil && $0.noteWithheld == true })
        // Whether there is a text isn't told either.
        _ = try set(nil)
        #expect(try list().last?.noteWithheld == true)
        #expect(!f.bytes.contains { data in ["bank", "plants"].contains { String(decoding: data, as: UTF8.self).contains($0) } })
    }

    @Test func textFromThisServerIsGiven() throws {
        fire(try set("tests failed", by: cameron), on: mine)
        let pending = try set("check the build", by: cameron)
        #expect(try list().map(\.note) == ["tests failed", "check the build"])
        #expect(try list().allSatisfy { $0.noteWithheld == nil })
        // By now it is the user's.
        _ = store.updateReminderNote("check the build, then call Sam", reminderID: pending.id, forSessionID: mine.id)
        #expect(try list().last?.note == nil && list().last?.noteWithheld == true)
    }

    /// Two servers can have one name.
    @Test func textFromAnotherServerIsWithheld() throws {
        _ = try set("check the build", by: ReminderRequester(serverName: "cameron", pin: "PIN-OTHER"))
        #expect(try list().map(\.noteWithheld) == [true])
        #expect(try list().map(\.note) == [nil])
    }

    @Test func noNamesOfSessions() throws {
        _ = try set(nil)
        _ = try list()
        #expect(!f.bytes.contains { String(decoding: $0, as: UTF8.self).contains("Client work") })
    }

    @Test func neverTellsNothing() throws {
        _ = try set("check the build", by: cameron)
        let request = try ChannelRequest.validate(try ChannelRequest(verb: "reminder.list").encoded())
        let data = try #require(store.answerProgramRequest(.success(request), from: tab.id, policy: .never))
        #expect(try ChannelAnswer.decode(data).status == .off)
        #expect(try ChannelAnswer.decode(data).result == nil)
    }
}
