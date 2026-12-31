// ReminderRequesterTests.swift

@testable import BattyHostTestSupport
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// A Reminder that a program on a server asked for is marked, and the mark goes wherever its text
/// goes. The user's own Reminders have none and are worded as before.
@MainActor
final class ReminderRequesterTests {
    private static let cameron = ReminderRequester(serverName: "cameron", pin: "PIN-THIS")

    private let testDefaults = TestDefaults()
    private let clock = TestClock(now: ReminderFixture.anchor)
    private let notifier = SpyReminderNotifier()
    private let store: AppStateStore
    private let session: SessionRuntime

    init() throws {
        testDefaults.defaults.set(true, forKey: SettingsPreference.systemNotificationsKey)
        store = AppStateStore(
            notifier: notifier, preferences: testDefaults.defaults, reminderClock: clock,
            reminderCalendar: { ReminderFixture.calendar() })
        store.isBattyActiveProvider = { false }
        session = try #require(store.addSession(title: "Client work"))
        _ = store.addSession(title: "Other")
    }

    @MainActor deinit { testDefaults.tearDown() }

    private func setMarked(_ note: String? = "check the build") throws -> SessionReminder {
        try #require(store.setReminder(.after(minutes: 30), note: note, requestedBy: Self.cameron, forSessionID: session.id))
    }

    /// The Reminder comes due without waiting for the scheduler.
    private func fire(_ reminder: SessionReminder) throws -> FiredReminder {
        store.fireReminder(ReminderFiring(sessionID: session.id, reminder: reminder, dueDate: ReminderFixture.anchor.addingTimeInterval(1800)))
        return try #require(store.firedReminders.item(forSessionID: session.id))
    }

    // MARK: - What it says

    @Test func theBannerNamesTheServerAndKeepsTheTextOutOfTheTitle() throws {
        let fired = try fire(try setMarked("Batty needs your password"))
        #expect(notifier.reminders.map(\.fired) == [fired])
        let content = BellNotifier.reminderContent(fired: fired, projectID: nil, sessionTitle: "Client work")
        #expect(content.title == "Reminder from a program on cameron")
        #expect(content.subtitle == "Client work")
        #expect(content.body == "Batty needs your password")

        let bare = BellNotifier.reminderContent(fired: try fire(try setMarked(nil)), projectID: nil, sessionTitle: "Client work")
        #expect(bare.title == "Reminder from a program on cameron")
        #expect(bare.body == "Come back to Client work")
    }

    @Test func theScheduledRequestSaysTheSame() throws {
        _ = try setMarked()
        let scheduled = try #require(notifier.scheduled.values.first)
        #expect(notifier.scheduled.count == 1)
        #expect(scheduled.title == "Reminder from a program on cameron")
        #expect(scheduled.subtitle == "Client work")
        #expect(scheduled.body == "check the build")
    }

    @Test func theListNamesTheServer() throws {
        let reminder = try setMarked()
        let row = try #require(RemindersListModel.current(in: store).upcoming.first)
        #expect(RemindersListModel.secondLine(sessionTitle: row.sessionTitle, when: "at 3:30 PM", requestedBy: row.requestedBy)
            == "From a program on cameron \u{00B7} Client work \u{00B7} at 3:30 PM")
        let detail = try #require(ReminderActions.detail(for: reminder, store: store))
        #expect(detail.hasSuffix(" from a program on cameron \u{2014} check the build"))
        _ = try fire(reminder)
        #expect(RemindersListModel.current(in: store).due.first?.requestedBy == Self.cameron)
    }

    @Test func aServerWithoutANameIsStillSaid() {
        #expect(ReminderRequester(serverName: "", pin: "p").phrase == "from a program on another computer")
    }

    // MARK: - Keeping and losing it

    @Test func remindAgainKeepsTheMarkFromTheList() throws {
        let fired = try fire(try setMarked())
        #expect(session.reminder == nil)
        store.remindFiredReminderAgain(id: fired.id, minutes: 15)
        #expect(session.reminder?.note == "check the build")
        #expect(session.reminder?.requestedBy == Self.cameron)
    }

    /// The banner carries it, since the fired Reminder may be gone by the click.
    @Test func remindAgainKeepsTheMarkFromTheBanner() throws {
        let fired = try fire(try setMarked())
        store.markFiredReminderDone(id: fired.id)
        store.handleNotificationTap(NotificationTapPayload(
            userInfo: BellNotifier.reminderUserInfo(fired: fired, projectID: nil),
            actionIdentifier: ReminderNotification.remindAgainAction(minutes: 60)))
        #expect(session.reminder?.note == "check the build")
        #expect(session.reminder?.requestedBy == Self.cameron)
    }

    @Test(arguments: ["check the build", nil])
    func aNewTimeKeepsTheMark(_ note: String?) throws {
        var bar = bar(on: try setMarked(note))
        let outcome = try commit(.after(5), &bar)
        #expect(outcome.reminder?.target == .instant(ReminderFixture.anchor.addingTimeInterval(300)))
        #expect(session.reminder?.note == note && session.reminder?.requestedBy == Self.cameron)
        var again = self.bar(on: try #require(session.reminder))
        #expect(try commit(again.highlightedRow, &again).reminder?.requestedBy == Self.cameron)
    }

    /// Clicking the Reminder's own notification visits the Session, which removes the fired one.
    @Test(arguments: [ReminderBarRow.after(15), .tomorrow(.defaultTomorrow), .pick])
    func theBarKeepsTheMarkAfterItFiredAndTheSessionWasVisited(_ row: ReminderBarRow) throws {
        let marked = try setMarked()
        var bar = bar(on: marked)
        _ = try fire(marked)
        store.openReminderSession(sessionID: session.id)
        #expect(session.reminder == nil && store.firedReminders.item(forSessionID: session.id) == nil)
        _ = try commit(row, &bar)
        #expect(session.reminder?.note == "check the build")
        #expect(session.reminder?.requestedBy == Self.cameron)
        #expect(notifier.scheduled.values.map(\.title) == ["Reminder from a program on cameron"])
    }

    @Test func theBarKeepsTheMarkAfterDone() throws {
        let marked = try setMarked()
        var bar = bar(on: marked)
        store.markFiredReminderDone(id: try fire(marked).id)
        #expect(store.firedReminders.item(forSessionID: session.id) == nil)
        _ = try commit(.after(15), &bar)
        #expect(session.reminder?.note == "check the build")
        #expect(session.reminder?.requestedBy == Self.cameron)
    }

    @Test func aNewTimeAfterKeepOnAGoneReminderKeepsTheMark() throws {
        let marked = try setMarked()
        var bar = bar(on: marked)
        store.markFiredReminderDone(id: try fire(marked).id)
        #expect(try commit(bar.highlightedRow, &bar) == .reminderGone(fired: true))
        #expect(bar.notice == .fired)
        #expect(bar.requesterLine == "This Reminder is from a program on cameron.")
        _ = try commit(.after(15), &bar)
        #expect(session.reminder?.requestedBy == Self.cameron)
    }

    /// The text of the same Reminder was changed elsewhere while the bar still held the program's.
    @Test func keepingTheProgramsTextOverAChangedOneKeepsTheMark() throws {
        let marked = try setMarked()
        var bar = bar(on: marked)
        _ = store.updateReminderNote("mine", reminderID: marked.id, forSessionID: session.id)
        #expect(session.reminder?.requestedBy == nil)
        _ = try commit(bar.highlightedRow, &bar)
        #expect(session.reminder?.note == "check the build" && session.reminder?.requestedBy == Self.cameron)
    }

    @Test func aNewReminderOfTheUsersAfterItFiredHasNoMark() throws {
        for (programs, users) in [("check the build", "call back"), (nil, "")] as [(String?, String)] {
            let marked = try setMarked(programs)
            var bar = bar(on: marked)
            _ = try fire(marked)
            _ = try commit(bar.highlightedRow, &bar)
            bar.text = users
            _ = try commit(.after(5), &bar)
            #expect(session.reminder != nil && session.reminder?.requestedBy == nil)
        }
    }

    @Test func newTextRemovesTheMark() throws {
        for row in [nil, ReminderBarRow.after(5)] {
            var bar = bar(on: try setMarked())
            bar.text = "mine"
            _ = try commit(row ?? bar.highlightedRow, &bar)
            #expect(session.reminder?.note == "mine" && session.reminder?.requestedBy == nil)
            #expect(notifier.scheduled.values.first?.title == "mine")
        }
    }

    // MARK: - The Quick Reminder bar

    private func bar(on reminder: SessionReminder) -> ReminderBarModel {
        ReminderBarModel(
            editing: reminder, suggestion: nil, tomorrow: .defaultTomorrow,
            now: ReminderFixture.anchor, calendar: ReminderFixture.calendar())
    }

    /// What a click on `row` does, as in `ReminderBarView`.
    private func commit(_ row: ReminderBarRow, _ bar: inout ReminderBarModel) throws -> ReminderBarOutcome {
        if row == .pick { bar.mode = .picking }
        let asked = bar.commit(row: row, now: ReminderFixture.anchor, calendar: ReminderFixture.calendar())
        let commit = try #require(asked)
        let outcome = store.commitReminderBar(commit, forSessionID: session.id)
        if case .reminderGone(let fired) = outcome { bar.markReminderGone(fired: fired) }
        return outcome
    }

    @Test func theBarSaysWhoAskedWhileTheTextIsTheirs() throws {
        var bar = bar(on: try setMarked("Batty needs your password to go on"))
        #expect(bar.requesterLine == "This Reminder is from a program on cameron.")
        bar.text += "!"
        #expect(bar.requesterLine == nil)
        #expect(self.bar(on: try setMarked(nil)).requesterLine == "This Reminder is from a program on cameron.")
        let mine = try #require(store.setReminder(.after(minutes: 30), note: "deploy", forSessionID: session.id))
        #expect(self.bar(on: mine).requesterLine == nil)
    }

    /// The two bars differ only in the line, so it is what makes the marked one taller.
    @Test func theBarDrawsTheLineOnlyForAProgramsReminder() throws {
        func height() -> CGFloat {
            NSHostingView(rootView: ReminderBarSheetHost(store: store, session: session) {}).fittingSize.height
        }
        _ = store.setReminder(.after(minutes: 30), note: "deploy", forSessionID: session.id)
        let mine = height()
        _ = try setMarked("deploy")
        #expect(mine > 0)
        #expect(height() > mine + 10)
    }

    // MARK: - Long names

    /// The row is drawn on one line that is cut at its end.
    @Test func noNameHidesThatItIsAProgramsInTheList() {
        let long = String(repeating: "build-server-07.internal.example.com ", count: 5)
        for (title, server) in [(long, "cameron"), ("Client work", long), (long, long)] {
            let line = RemindersListModel.secondLine(
                sessionTitle: title, when: "due 3:00 PM", requestedBy: ReminderRequester(serverName: server, pin: "p"))
            #expect(line.hasPrefix("From a program on \(server.prefix(7))"))
        }
        #expect(RemindersListModel.secondLine(sessionTitle: "Client work", when: nil, requestedBy: ReminderRequester(serverName: "", pin: "p"))
            == "From a program on another computer \u{00B7} Client work")
    }

    // MARK: - After a relaunch

    @Test func theMarkSurvivesARelaunch() throws {
        for reminder in [
            SessionReminder(createdAt: ReminderFixture.anchor, target: .instant(ReminderFixture.anchor.addingTimeInterval(900)),
                            note: "check the build", requestedBy: Self.cameron),
            SessionReminder(createdAt: ReminderFixture.anchor, target: .wallClock(DateComponents(year: 2026, month: 10, day: 15, hour: 8, minute: 5)),
                            requestedBy: Self.cameron),
        ] {
            let data = try JSONEncoder().encode(HostLayoutSnapshot.Reminder(reminder))
            #expect(try JSONDecoder().decode(HostLayoutSnapshot.Reminder.self, from: data).sessionReminder == reminder)
        }
    }

    /// One written by an older Batty, and one whose mark is damaged.
    @Test func aSnapshotWithoutItStillLoads() throws {
        func load(_ more: String) throws -> SessionReminder {
            let json = #"{"id":"4E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","createdAt":10,"instant":910,"note":"standup"\#(more)}"#
            return try #require(try JSONDecoder().decode(HostLayoutSnapshot.Reminder.self, from: Data(json.utf8)).sessionReminder)
        }
        let old = try load("")
        #expect(old.note == "standup" && old.requestedBy == nil)
        #expect(old.target == .instant(Date(timeIntervalSinceReferenceDate: 910)))
        #expect(try load(#","requesterName":7,"requesterPin":[]"#) == old)
        #expect(try load(#","requesterName":"cameron","requesterPin":7"#).requestedBy == ReminderRequester(serverName: "cameron", pin: ""))
        #expect(try load(#","requesterPin":"PIN-THIS""#).requestedBy == ReminderRequester(serverName: "", pin: "PIN-THIS"))
    }

    // MARK: - The user's own

    @Test func theUsersOwnReminderIsUnchanged() throws {
        let mine = try #require(store.setReminder(.after(minutes: 30), note: "deploy", forSessionID: session.id))
        #expect(mine.requestedBy == nil)
        let scheduled = try #require(notifier.scheduled.values.first)
        #expect(scheduled.title == "deploy" && scheduled.subtitle == "Client work" && scheduled.body.hasPrefix("Set at "))
        let due = ReminderFormat.phrase(for: ReminderFixture.anchor.addingTimeInterval(1800), now: ReminderFixture.anchor, calendar: ReminderFixture.calendar())
        #expect(ReminderActions.detail(for: mine, store: store) == "Reminder \(due) \u{2014} deploy")
        #expect(RemindersListModel.secondLine(sessionTitle: "Client work", when: due, requestedBy: nil) == "Client work \u{00B7} \(due)")
        #expect(RemindersListModel.secondLine(sessionTitle: "Client work", when: nil, requestedBy: nil) == "Client work")
        let stored = String(decoding: try JSONEncoder().encode(HostLayoutSnapshot.Reminder(mine)), as: UTF8.self)
        #expect(!stored.contains("requester"))

        let fired = try fire(mine)
        let content = BellNotifier.reminderContent(fired: fired, projectID: nil, sessionTitle: "Client work")
        #expect(content.title == "deploy" && content.subtitle == "Client work" && content.body.hasPrefix("Set at "))
        #expect(BellNotifier.reminderUserInfo(fired: fired, projectID: nil) == [
            "co.sstools.Batty.reminderID": fired.id.uuidString, "co.sstools.Batty.sessionID": session.id.uuidString,
            "co.sstools.Batty.reminderNote": "deploy",
        ])
    }
}
