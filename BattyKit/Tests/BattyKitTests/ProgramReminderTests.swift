// ProgramReminderTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import Foundation
import GatewayProtocol
import Testing

/// `session.remind` and `reminder.cancel` from a program in a remote terminal.
@MainActor
struct ProgramReminderTests {
    typealias Row = RemoteRequestQuestion.Row

    private static let note = "It notifies you even if this Session is muted."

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

    private func shown(_ day: Int, _ hour: Int, _ minute: Int) -> String {
        ReminderFormat.absolute(date(day, hour, minute), calendar: ReminderFixture.calendar())
    }

    private func remind(_ args: [String: ChannelJSON]) throws { try f.send(.sessionRemind, args, from: tab, to: store) }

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
        let question = try #require(try f.question(tab))
        #expect(question.title == "A program on cameron wants to set a Reminder for this Session")
        #expect(question.rows == [Row(label: "Reminder", before: nil, after: "check the build"),
                                  Row(label: "When", before: nil, after: shown(15, 17, 30))])
        #expect(question.note == Self.note)
        try f.allow(tab)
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

    @Test func nothingIsSetBeforeAllow() throws {
        try remind(["text": .string("check the build"), "in": .string("30m")])
        #expect(mine.reminder == nil && store.reminderScheduler.pendingCount == 0 && f.notifier.scheduled.isEmpty)
        #expect(f.answers.isEmpty)
    }

    @Test func dontAllowKeepsTheUsersReminder() throws {
        let own = try setMine()
        let scheduled = f.notifier.scheduled
        for args in [["text": .string("check the build"), "in": .string("30m")], ["cancel": .bool(true)]] as [[String: ChannelJSON]] {
            try remind(args)
            let offers = try f.offers(tab)
            offers.decline(try #require(offers.offer).id)
            #expect(f.answers.last?.status == .declined && f.answers.last?.result == nil)
            #expect(mine.reminder == own && f.notifier.scheduled == scheduled)
        }
    }

    @Test func replacingShowsTheOldTextAndTime() throws {
        let own = try setMine()
        try remind(["text": .string("check the build"), "at": .string("18:15")])
        let question = try #require(try f.question(tab))
        #expect(question.title == "A program on cameron wants to replace this Session's Reminder")
        #expect(question.rows == [Row(label: "Reminder", before: "call the bank", after: "check the build"),
                                  Row(label: "When", before: shown(15, 17, 30), after: shown(14, 18, 15))])
        #expect(question.note == Self.note)
        try f.allow(tab)
        #expect(mine.reminder?.target == .instant(date(14, 18, 15)))
        #expect(f.notifier.scheduled.count == 1 && f.notifier.scheduled[ScheduledReminderNotification.identifier(for: own.id)] == nil)
        #expect(try edit().reminder?.kind == "instant")
        #expect(!f.bytes.contains { String(decoding: $0, as: UTF8.self).contains("bank") })
    }

    @Test func aReminderWithoutTextShowsWhatItWillSay() throws {
        try remind(["in": .string("30m")])
        #expect(try f.question(tab)?.rows.first == Row(label: "Reminder", before: nil, after: "Come back to Client work"))
        try f.allow(tab)
        let reminder = try #require(mine.reminder)
        #expect(reminder.note == nil && reminder.requestedBy != nil)
        #expect(f.notifier.scheduled.values.first?.body == "Come back to Client work")
        #expect(try edit().reminder?.note == nil)
    }

    @Test func aDurationCountsFromAllow() async throws {
        try remind(["text": .string("check the build"), "in": .string("30m")])
        #expect(try f.question(tab)?.rows.last == Row(label: "When", before: nil, after: "30 min after you click Allow"))
        await pass(40)
        try f.allow(tab)
        #expect(mine.reminder?.target == .instant(date(14, 16, 10)))
        #expect(mine.reminder?.createdAt == date(14, 15, 40))
        #expect(try edit().reminder?.dueAt == "2026-10-14T23:10:00Z")
    }

    @Test func aLongDurationIsInDaysAndHours() throws {
        for (given, expected) in [("90m", ["1 hr", "30 min"]), ("48h", ["2 days"]), ("168h", ["7 days"])] {
            try remind(["in": .string(given)])
            let when = try #require(try f.question(tab)?.rows.last?.after)
            #expect(expected.allSatisfy(when.contains) && when.hasSuffix(" after you click Allow"), "\(when)")
            try f.offers(tab).withdraw()
        }
    }

    /// The server's clock and zone play no part.
    @Test func aClockTimeIsThisMacs() throws {
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let there = f.remoteTab()
        let session = f.session([there])
        // Thursday, October 15, 07:00 there.
        let store = f.store([session], zone: tokyo)
        try f.send(.sessionRemind, ["at": .string("17:30")], from: there, to: store)
        let due = ReminderFixture.date(2026, 10, 15, 17, 30, in: tokyo)
        #expect(try f.question(there)?.rows.last?.after == ReminderFormat.absolute(due, calendar: ReminderFixture.calendar(in: tokyo)))
        try f.allow(there)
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

    @Test func aTimeThatPassesWhileAskingFails() async throws {
        let own = try setMine()
        try remind(["at": .string("15:30")])
        await pass(31)
        try f.allow(tab)
        #expect(f.answers.map(\.status) == [.failed])
        #expect(f.answers.last?.message == "that time has already passed")
        #expect(mine.reminder == own)
        #expect(try f.offers(tab).offer == nil)
    }

    /// The question named the day, so it doesn't move to the next one by itself.
    @Test func aQuestionLeftOvernightAsksAgain() async throws {
        try remind(["tomorrow": .bool(true), "at": .string("17:30")])
        #expect(try f.question(tab)?.rows.last?.after == shown(15, 17, 30))
        await pass(10 * 60)
        try f.allow(tab)
        #expect(mine.reminder == nil && f.answers.isEmpty)
        #expect(try f.question(tab)?.rows.last?.after == shown(16, 17, 30))
        try f.allow(tab)
        #expect(mine.reminder?.fireDate(calendar: ReminderFixture.calendar()) == date(16, 17, 30))
        #expect(f.answers.map(\.status) == [.ok])
    }

    @Test func aReminderThatFiresMeanwhileAsksAgain() throws {
        let own = try setMine()
        try remind(["text": .string("check the build"), "in": .string("30m")])
        store.fireReminder(ReminderFiring(sessionID: mine.id, reminder: own, dueDate: date(15, 17, 30)))
        try f.allow(tab)
        #expect(mine.reminder == nil && f.answers.isEmpty)
        #expect(try f.question(tab)?.title == "A program on cameron wants to set a Reminder for this Session")
        try f.allow(tab)
        #expect(mine.reminder?.note == "check the build")
        #expect(store.firedReminders.item(forSessionID: mine.id)?.note == "call the bank")
    }

    @Test func aReminderEditedMeanwhileAsksAgain() throws {
        let own = try setMine()
        try remind(["text": .string("check the build"), "in": .string("30m")])
        _ = store.updateReminderNote("call the bank today", reminderID: own.id, forSessionID: mine.id)
        try f.allow(tab)
        #expect(mine.reminder?.note == "call the bank today" && f.answers.isEmpty)
        #expect(try f.question(tab)?.rows.first?.before == "call the bank today")
    }

    @Test func theSameReminderAgainIsNotAsked() throws {
        for args in [["text": .string("check the build"), "at": .string("17:30")],
                     ["note": .string("check the build"), "tomorrow": .bool(true), "at": .string("6:45")]] as [[String: ChannelJSON]] {
            try remind(args)
            try f.allow(tab)
            let set = try #require(mine.reminder)
            let again = try f.answer(.sessionRemind, args, from: tab, to: store)
            #expect(again.result(as: ChannelReminderEdit.self)?.changed == false)
            #expect(again.result(as: ChannelReminderEdit.self)?.reminder?.id == set.id)
            #expect(mine.reminder == set)
        }
        // A duration is another time each time.
        try remind(["text": .string("check the build"), "in": .string("30m")])
        #expect(try f.question(tab) != nil)
    }

    /// Otherwise a program could try texts until one is answered without a question.
    @Test func anEqualReminderOfTheUsersIsAsked() throws {
        let own = try setMine()
        try remind(["text": .string("call the bank"), "tomorrow": .bool(true), "at": .string("17:30")])
        #expect(try f.question(tab)?.rows.first == Row(label: "Reminder", before: "call the bank", after: "call the bank"))
        #expect(mine.reminder == own && f.answers.isEmpty)
        try f.offers(tab).withdraw()

        // Nor is one that a program on another server set.
        let elsewhere = ReminderRequester(serverName: "gordon", pin: "PIN-OTHER")
        _ = store.setReminder(.tomorrow(hour: 17, minute: 30), note: "call the bank", requestedBy: elsewhere, forSessionID: mine.id)
        try remind(["text": .string("call the bank"), "tomorrow": .bool(true), "at": .string("17:30")])
        #expect(try f.question(tab) != nil && f.answers.isEmpty)
    }

    @Test func theUsersTomorrowTimeIsNotTold() throws {
        try remind(["text": .string("check the build"), "tomorrow": .bool(true)])
        #expect(try f.question(tab)?.rows.last?.after == shown(15, 8, 5))
        try f.allow(tab)
        #expect(mine.reminder?.fireDate(calendar: ReminderFixture.calendar()) == date(15, 8, 5))
        let told = try #require(try edit().reminder)
        #expect(told.dueAt == nil && told.kind == "tomorrow" && told.note == "check the build")
        #expect(store.tomorrowReminderTime == ReminderTime(hour: 8, minute: 5))
    }

    /// The Tab went to another Session while the question was open.
    @Test func aTabThatMovedAsksAgain() throws {
        try remind(["text": .string("check the build"), "in": .string("30m")])
        mine.tree.allPanes[0].tabs.removeAll { $0.id == tab.id }
        other.tree.allPanes[0].tabs.append(tab)
        try f.allow(tab)
        #expect(mine.reminder == nil && other.reminder == nil && f.answers.isEmpty)
        #expect(try f.question(tab)?.sessionID == other.id)
    }

    @Test func aHostileTextIsOneCleanLine() throws {
        try remind(["text": .string("check\n\u{1B}[31mthe\u{202E} build\u{200B}"), "in": .string("30m")])
        #expect(try f.question(tab)?.rows.first?.after == "check [31mthe build")
        try f.allow(tab)
        #expect(mine.reminder?.note == "check [31mthe build")
    }

    // MARK: - Cancelling

    @Test func cancelWithNothingPendingIsNotAsked() throws {
        _ = store.setReminder(.after(minutes: 50), note: "theirs", forSessionID: other.id)
        let answer = try f.answer(.sessionRemind, ["cancel": .bool(true)], from: tab, to: store)
        #expect(answer.result == .object(["sessionID": .string(mine.id.uuidString), "changed": .bool(false), "cancelled": .bool(false)]))
        #expect(other.reminder?.note == "theirs")
    }

    @Test func cancelNeverTellsTheText() throws {
        _ = try setMine()
        try remind(["cancel": .bool(true)])
        let question = try #require(try f.question(tab))
        #expect(question.title == "A program on cameron wants to cancel this Session's Reminder")
        #expect(question.rows == [Row(label: "Reminder", before: "call the bank", after: ""),
                                  Row(label: "When", before: shown(15, 17, 30), after: "")])
        #expect(question.note == nil)
        try f.allow(tab)
        #expect(mine.reminder == nil && f.notifier.scheduled.isEmpty)
        #expect(f.answers.last?.result == .object(["sessionID": .string(mine.id.uuidString), "changed": .bool(true), "cancelled": .bool(true)]))
    }

    @Test func cancelByIDTakesPendingAndDue() throws {
        let own = try setMine()
        try f.send(.reminderCancel, ["id": .string(own.id.uuidString)], from: tab, to: store)
        #expect(try f.question(tab)?.title == "A program on cameron wants to cancel this Session's Reminder")
        try f.allow(tab)
        #expect(mine.reminder == nil)
        #expect(f.answers.last?.result == .object(["sessionID": .string(mine.id.uuidString), "changed": .bool(true),
                                                   "id": .string(own.id.uuidString), "result": .string("cancelled")]))

        let due = try setMine("water the plants")
        store.fireReminder(ReminderFiring(sessionID: mine.id, reminder: due, dueDate: date(15, 17, 30)))
        try f.send(.reminderCancel, ["id": .string(due.id.uuidString)], from: tab, to: store)
        let question = try #require(try f.question(tab))
        #expect(question.title == "A program on cameron wants to remove this Session's due Reminder")
        #expect(question.rows == [Row(label: "Reminder", before: "water the plants", after: ""),
                                  Row(label: "When", before: shown(15, 17, 30), after: "")])
        #expect(store.firedReminders.item(forSessionID: mine.id) != nil)
        try f.allow(tab)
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

    @Test func aReminderGoneByAllowFails() throws {
        let own = try setMine()
        try f.send(.reminderCancel, ["id": .string(own.id.uuidString)], from: tab, to: store)
        let replacement = try setMine("something else")
        try f.allow(tab)
        #expect(f.answers.map(\.status) == [.failed])
        #expect(mine.reminder == replacement)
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
