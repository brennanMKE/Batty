// ReminderXPCTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
private func fire(_ store: AppStateStore, _ session: SessionRuntime, minutes: Int, note: String? = nil) throws -> UUID {
    let reminder = try #require(store.setReminder(.after(minutes: minutes), note: note, forSessionID: session.id))
    store.fireReminder(ReminderFiring(sessionID: session.id, reminder: reminder, dueDate: ReminderFixture.anchor.addingTimeInterval(Double(minutes) * 60)))
    return reminder.id
}

@MainActor
struct ReminderListXPCTests {
    private let testDefaults = TestDefaults()

    @Test func listsPendingAcrossWindows() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let a = store.sessions[0]
        let b = try #require(store.addSession(title: "B"))
        let ra = try #require(store.setReminder(.after(minutes: 30), note: "later", forSessionID: a.id))
        let rb = try #require(store.setReminder(.after(minutes: 10), forSessionID: b.id))
        let reply = try #require(EditVerbsTestSupport.reply(store.reminderListForXPC(ReminderListRequest(sessionID: nil))))
        #expect(reply.reminders.map(\.id) == [rb.id, ra.id])
        #expect(reply.reminders.allSatisfy { $0.state == .pending && $0.kind == .instant && $0.read == nil })
        #expect(reply.reminders.last?.note == "later")
        #expect(reply.reminders.first?.sessionName == "B")
    }

    @Test func listsDueWithReadFlag() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = try #require(store.addSession(title: "B"))
        let id = try fire(store, session, minutes: 5, note: "ping")
        let entry = try #require(EditVerbsTestSupport.reply(store.reminderListForXPC(ReminderListRequest(sessionID: nil)))?.reminders.first)
        #expect(entry.id == id)
        #expect(entry.state == .due)
        #expect(entry.read == false)
        #expect(entry.kind == nil)
        #expect(entry.note == "ping")
    }

    @Test func orderMatchesTheRemindersPopover() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let a = store.sessions[0]
        let b = try #require(store.addSession(title: "B"))
        let dueID = try fire(store, b, minutes: 5)
        let pending = try #require(store.setReminder(.after(minutes: 20), forSessionID: a.id))
        let ids = EditVerbsTestSupport.reply(store.reminderListForXPC(ReminderListRequest(sessionID: nil)))?.reminders.map(\.id)
        let model = RemindersListModel.current(in: store)
        #expect(ids == [dueID, pending.id])
        #expect(ids == model.due.map(\.fired.id) + model.upcoming.map(\.reminder.id))
    }

    @Test func sessionFilterNarrowsTheList() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let a = store.sessions[0]
        let b = try #require(store.addSession(title: "B"))
        _ = store.setReminder(.after(minutes: 30), forSessionID: a.id)
        let rb = try #require(store.setReminder(.after(minutes: 10), forSessionID: b.id))
        let reply = EditVerbsTestSupport.reply(store.reminderListForXPC(ReminderListRequest(sessionID: b.id)))
        #expect(reply?.reminders.map(\.id) == [rb.id])
        #expect(EditVerbsTestSupport.failure(store.reminderListForXPC(ReminderListRequest(sessionID: UUID()))) == "unknown session id")
    }

    @Test func sessionFilterIsEchoedInTheReply() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let b = try #require(store.addSession(title: "B"))
        let reply = EditVerbsTestSupport.reply(store.reminderListForXPC(ReminderListRequest(sessionID: b.id)))
        #expect(reply?.sessionID == b.id)
    }

    @Test func unfilteredListHasNoSessionID() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let reply = try #require(EditVerbsTestSupport.reply(store.reminderListForXPC(ReminderListRequest(sessionID: nil))))
        #expect(reply.sessionID == nil)
        let object = try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(reply)) as? [String: Any])
        #expect(object["sessionID"] == nil)
    }
}

@MainActor
struct ReminderCancelXPCTests {
    private let testDefaults = TestDefaults()

    @Test func cancelsAPendingReminderById() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = try #require(store.addSession(title: "B"))
        let reminder = try #require(store.setReminder(.after(minutes: 10), forSessionID: session.id))
        let reply = EditVerbsTestSupport.reply(store.reminderCancelForXPC(ReminderCancelRequest(id: reminder.id)))
        #expect(reply == ReminderCancelReply(id: reminder.id, sessionID: session.id, result: .cancelled))
        #expect(session.reminder == nil)
    }

    @Test func removesADueReminderById() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = try #require(store.addSession(title: "B"))
        let id = try fire(store, session, minutes: 5)
        let reply = EditVerbsTestSupport.reply(store.reminderCancelForXPC(ReminderCancelRequest(id: id)))
        #expect(reply?.result == .removed)
        #expect(store.firedReminders.items.isEmpty)
    }

    @Test func cancelReplyNeverSaysPending() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = try #require(store.addSession(title: "B"))
        let reminder = try #require(store.setReminder(.after(minutes: 10), forSessionID: session.id))
        let reply = try #require(EditVerbsTestSupport.reply(store.reminderCancelForXPC(ReminderCancelRequest(id: reminder.id))))
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any])
        #expect(object["result"] as? String == "cancelled")
        #expect(object["state"] == nil)
    }

    @Test func unknownIdExits4() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        #expect(EditVerbsTestSupport.failure(store.reminderCancelForXPC(ReminderCancelRequest(id: UUID()))) == "unknown reminder id")
    }

    @Test func otherSessionsRemindersAreUntouched() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let a = store.sessions[0]
        let b = try #require(store.addSession(title: "B"))
        let dueID = try fire(store, a, minutes: 1)
        _ = store.setReminder(.after(minutes: 30), forSessionID: a.id)
        let cancel = try #require(store.setReminder(.after(minutes: 10), forSessionID: b.id))
        _ = EditVerbsTestSupport.reply(store.reminderCancelForXPC(ReminderCancelRequest(id: cancel.id)))
        #expect(a.reminder != nil)
        #expect(store.firedReminders.items.map(\.id) == [dueID])
    }
}
