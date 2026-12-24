// HostLayoutUnreadTests.swift

import AppKit
@testable import BattyKit
import BelfryProtocol
import Foundation
import Testing

/// What still waited for the user when Batty quit is back after the relaunch:
/// the unread Bell Feed rows with their badges, and the due Reminders.
@MainActor
final class HostLayoutUnreadTests {
    private typealias Snapshot = HostLayoutSnapshot
    private static let secret = "Claude needs your permission"

    private let testDefaults = TestDefaults()
    private let notifier = SpyBellNotifier()
    @MainActor deinit { testDefaults.tearDown() }

    /// One Window whose first Session is selected, and a second that waits.
    private struct Before {
        let store: AppStateStore
        let window: WindowRuntime
        let waiting: SessionRuntime
        let tab: TabRuntime
    }

    private func before() throws -> Before {
        let store = AppStateStore(preferences: testDefaults.defaults, reminderClock: TestClock(now: ReminderFixture.anchor), reminderCalendar: { ReminderFixture.calendar() })
        store.isBattyActiveProvider = { false }
        let window = store.windows[0]
        let waiting = window.addSession(title: "waiting")
        window.selectedSessionID = window.sessions[0].id
        return Before(store: store, window: window, waiting: waiting, tab: try #require(waiting.focusedPaneAnyKind.activeTab))
    }

    private func saved(_ store: AppStateStore) throws -> Snapshot {
        let data = try Snapshot.capture(windows: store.windows, frame: { _ in nil }, held: store.heldRemoteLayout).encoded()
        guard case .loaded(let snapshot, let losses) = Snapshot.load(data) else { throw CocoaError(.coderReadCorrupt) }
        #expect(losses == 0)
        return snapshot
    }

    private func relaunched(_ snapshot: Snapshot, remoteOn: Bool = false) -> AppStateStore {
        let defaults = testDefaults.defaults
        defaults.set(remoteOn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let channel = FakeRemoteChannel()
        let store = AppStateStore(
            notifier: notifier, preferences: defaults,
            featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: false),
            layoutSnapshot: snapshot, reminderClock: TestClock(now: ReminderFixture.anchor), reminderCalendar: { ReminderFixture.calendar() },
            remoteRestoreSpec: { RemoteTabSpec(server: $0, request: $1, channel: channel, clock: TestClock()) })
        store.isBattyActiveProvider = { false }
        return store
    }

    private func relaunched(_ store: AppStateStore) throws -> AppStateStore {
        relaunched(try saved(store))
    }

    /// `change` edits the file's JSON object.
    private func edited(_ snapshot: Snapshot, _ change: (inout [String: Any]) -> Void) throws -> Data {
        var object = try #require(try JSONSerialization.jsonObject(with: snapshot.encoded()) as? [String: Any])
        change(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }

    // MARK: - Bells

    @Test func unreadMarksSurviveARestart() throws {
        let b = try before()
        b.store.requestDesktopNotification(in: b.tab, title: "", body: Self.secret)
        #expect(b.waiting.unseenBellCount == 1)

        let after = try relaunched(b.store)
        let session = try #require(after.session(id: b.waiting.id))
        #expect(session.unseenBellCount == 1)
        #expect(session.focusedPaneAnyKind.unseenBellCount == 1)
        #expect(session.focusedPaneAnyKind.activeTab?.unseenBellCount == 1)
        #expect(after.bellFeed.unseenCount == 1)
        #expect(after.windows[0].sessions[0].unseenBellCount == 0)
        #expect(after.bellFeed.entries == b.store.bellFeed.entries.map { old in
            var old = old
            old.surfaceID = b.tab.id
            return old
        })
    }

    @Test func readRowsAreNotSaved() throws {
        let b = try before()
        let read = try #require(b.store.recordCLINotification(tabID: b.tab.id, title: "one", body: nil, playSound: false).reply?.bellID)
        b.store.recordCLINotification(tabID: b.tab.id, title: "two", body: nil, playSound: false)
        b.store.markBellSeen(id: read)
        #expect(b.store.bellFeed.entries.count == 2)

        let after = try relaunched(b.store)
        #expect(after.bellFeed.entries.map(\.message) == ["two"])
        #expect(after.session(id: b.waiting.id)?.unseenBellCount == 1)
    }

    @Test func repeatCountsComeBackAsBadges() throws {
        let b = try before()
        b.store.ringBell(in: b.tab, times: 3)
        #expect(b.store.bellFeed.entries.map(\.repeatCount) == [3])

        let after = try relaunched(b.store)
        let session = try #require(after.session(id: b.waiting.id))
        #expect(session.unseenBellCount == 3)
        after.markBellSeen(id: try #require(after.bellFeed.entries.first).id)
        #expect(session.unseenBellCount == 0)
        #expect(session.focusedPaneAnyKind.activeTab?.unseenBellCount == 0)
    }

    @Test func rowsKeepTheirTimeAndOrder() throws {
        let b = try before()
        let old = Date(timeIntervalSinceReferenceDate: 1_000), first = Date(timeIntervalSinceReferenceDate: 500)
        func row(_ message: String, _ time: Date, _ occurred: Date? = nil) -> BellFeedEntry {
            BellFeedEntry(timestamp: time, windowID: b.window.id.value, sessionID: b.waiting.id, paneID: UUID(), tabID: b.tab.id, surfaceID: b.tab.id,
                          message: message, summary: "short", firstOccurrenceAt: occurred, source: .remote)
        }
        // Recorded out of order, as a collapse or an older alert can.
        b.store.bellFeed.record(row("newer", old.addingTimeInterval(60)))
        b.store.bellFeed.record(row("older", old, first))

        let entries = try relaunched(b.store).bellFeed.entries
        #expect(entries.map(\.message) == ["newer", "older"])
        #expect(entries.map(\.timestamp) == [old.addingTimeInterval(60), old])
        #expect(entries.last?.firstOccurrenceAt == first)
        #expect(entries.allSatisfy { $0.summary == "short" && $0.source == .remote })
    }

    @Test func theSameTextMergesIntoTheRestoredRow() throws {
        let b = try before()
        b.store.recordCLINotification(tabID: b.tab.id, title: "again", body: nil, playSound: false)
        let after = try relaunched(b.store)
        after.recordCLINotification(tabID: b.tab.id, title: "again", body: nil, playSound: false)
        #expect(after.bellFeed.entries.map(\.repeatCount) == [2])
        #expect(after.session(id: b.waiting.id)?.unseenBellCount == 2)
        #expect(notifier.postedEntries.isEmpty)
    }

    @Test func aRowWhoseTabIsGoneIsDropped() throws {
        let b = try before()
        b.store.recordCLINotification(tabID: b.tab.id, title: "stays", body: nil, playSound: false)
        b.store.seedBellRow(tabID: UUID())
        #expect(b.store.bellFeed.unseenCount == 2)
        var snapshot = try saved(b.store)
        #expect(snapshot.unread?.bells.map(\.message) == ["stays"])
        // And one that is in the file all the same.
        snapshot.unread?.bells.append(Snapshot.Bell(id: UUID(), tabID: UUID(), timestamp: Date()))
        let after = relaunched(snapshot)
        #expect(after.bellFeed.entries.map(\.message) == ["stays"])
        #expect(try saved(after).unread?.bells.count == 1)
    }

    @Test func aTabInAnotherWindowKeepsItsRow() throws {
        let b = try before()
        let other = b.store.openWindowRuntime(for: WindowID())
        let tab = try #require(other.sessions[0].focusedPaneAnyKind.activeTab)
        b.store.recordCLINotification(tabID: tab.id, title: "other", body: nil, playSound: false)

        let after = try relaunched(b.store)
        #expect(after.bellFeed.entries.map(\.windowID) == [other.id.value])
        #expect(after.windows.map { $0.sessions.map(\.unseenBellCount).reduce(0, +) } == [0, 1])
    }

    @Test func restoringPostsNothing() throws {
        let b = try before()
        b.store.recordCLINotification(tabID: b.tab.id, title: "x", body: nil, playSound: true)
        let after = try relaunched(b.store)
        #expect(after.bellFeed.unseenCount == 1)
        #expect(notifier.postedEntries.isEmpty)
        #expect(after.bellDecisionHistory.records.isEmpty)
    }

    /// The Tab that is in front after the relaunch: its row comes back unread
    /// and is read when the user is there.
    @Test func theFrontTabsRowIsReadWhenTheUserLooks() throws {
        let b = try before()
        b.window.selectedSessionID = b.waiting.id
        b.store.seedBellRow(tabID: b.tab.id)
        let after = try relaunched(b.store)
        let window = NSWindow()
        after.registerNSWindow(window, for: after.windows[0].id)
        defer { after.unregisterNSWindow(window) }
        after.terminateHandler = {}
        after.keyWindowProvider = { window }
        #expect(after.session(id: b.waiting.id)?.unseenBellCount == 1)
        after.isBattyActiveProvider = { true }
        after.applicationActiveDidChange(true)
        #expect(after.bellFeed.entries.map(\.seen) == [true])
        #expect(after.session(id: b.waiting.id)?.unseenBellCount == 0)
    }

    @Test func aSystemRowIsNotSaved() throws {
        let b = try before()
        b.store.recordFootprintWarning(footprintBytes: 5_000_000_000, step: 1)
        #expect(b.store.bellFeed.unseenCount == 1)
        #expect(try saved(b.store).unread == nil)
    }

    /// Nobody waits for the answer after a relaunch.
    @Test func aProgramsQuestionIsNotSaved() throws {
        let b = try before()
        #expect(b.store.recordProgramQuestion(tabID: b.tab.id, message: "A program asks") != nil)
        #expect(b.store.bellFeed.unseenCount == 1)
        #expect(try saved(b.store).unread == nil)
        b.store.recordCLINotification(tabID: b.tab.id, title: "done", body: nil, playSound: false)
        #expect(try relaunched(b.store).bellFeed.entries.map(\.message) == ["done"])
    }

    @Test func aMutedSessionsOldRowComesBack() throws {
        let b = try before()
        b.store.recordCLINotification(tabID: b.tab.id, title: "old", body: nil, playSound: false)
        b.waiting.notificationsMuted = true
        let session = try #require(try relaunched(b.store).session(id: b.waiting.id))
        #expect(session.notificationsMuted)
        #expect(session.unseenBellCount == 1)
    }

    @Test func readingARestoredRowWithdrawsItsBanner() throws {
        let b = try before()
        b.store.recordCLINotification(tabID: b.tab.id, title: "x", body: nil, playSound: false)
        let id = b.store.bellFeed.entries[0].id
        let after = try relaunched(b.store)
        #expect(notifier.withdrawn.isEmpty)
        after.markBellSeen(id: id)
        #expect(notifier.withdrawn == [[id]])
    }

    // MARK: - The file

    @Test func nothingUnreadLeavesTheFileAsBefore() throws {
        let b = try before()
        b.store.bellFeed.record(BellFeedEntry(timestamp: Date(), windowID: UUID(), sessionID: UUID(), paneID: UUID(), tabID: b.tab.id, surfaceID: UUID(), seen: true))
        let data = try Snapshot.capture(windows: b.store.windows, frame: { _ in nil }).encoded()
        #expect(!String(decoding: data, as: UTF8.self).contains("unread"))
        let snapshot = try #require(Snapshot.decode(data))
        #expect(snapshot.unread == nil)
        #expect(relaunched(snapshot).bellFeed.entries.isEmpty)
    }

    @Test func oneBadRowCostsOnlyItself() throws {
        let b = try before()
        b.store.recordCLINotification(tabID: b.tab.id, title: "good", body: nil, playSound: false)
        let snapshot = try saved(b.store)
        try #require(snapshot.unread != nil)
        let data = try edited(snapshot) { file in
            var unread = file["unread"] as! [String: Any]
            var unknownSource = (unread["bells"] as! [[String: Any]])[0]
            unknownSource["id"] = UUID().uuidString
            unknownSource["source"] = "from a newer Batty"
            unknownSource["repeatCount"] = Int.max
            unread["bells"] = [["id": "no"], 7] + (unread["bells"] as! [Any]) + [unknownSource]
            unread["reminders"] = "no"
            file["unread"] = unread
        }
        guard case .loaded(let snapshot, let losses) = Snapshot.load(data) else {
            Issue.record("not loaded")
            return
        }
        #expect(losses == 0)
        let after = relaunched(snapshot)
        #expect(after.bellFeed.entries.map(\.message) == ["good", "good"])
        #expect(after.bellFeed.entries.contains { $0.source == .osc })
    }

    @Test(arguments: ["[]", "7", "null", "\"x\"", "{}"])
    func anUnreadableUnreadKeepsTheTerminals(value: String) throws {
        let b = try before()
        b.store.recordCLINotification(tabID: b.tab.id, title: "x", body: nil, playSound: false)
        let data = try edited(try saved(b.store)) { file in
            file["unread"] = try! JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)
        }
        guard case .loaded(let snapshot, let losses) = Snapshot.load(data) else {
            Issue.record("not loaded")
            return
        }
        #expect(losses == 0)
        #expect(snapshot.unread == nil)
        #expect(snapshot.allTabIDs.contains(b.tab.id))
    }

    @Test func theTextIsWrittenOnce() throws {
        let b = try before()
        let created = b.window.createPane(kind: .systemMetrics, contentFactory: { _ in nil })
        #expect(created != nil)
        b.store.recordCLINotification(tabID: b.tab.id, title: Self.secret, body: nil, playSound: false)
        let snapshot = try saved(b.store)
        #expect(snapshot.windowsWithViews != nil)
        #expect(String(decoding: try snapshot.encoded(), as: UTF8.self).components(separatedBy: Self.secret).count == 2)
    }

    @Test func aLongTextIsCut() throws {
        let b = try before()
        b.store.recordCLINotification(tabID: b.tab.id, title: String(repeating: "ä", count: 5_000), body: nil, playSound: false)
        #expect(try saved(b.store).unread?.bells.first?.message?.count == 1_000)
        #expect(b.store.bellFeed.entries[0].message?.count == 5_000)
    }

    /// A remote Tab and a remote Session that the closed gate held back keep
    /// what waited, through a launch that never shows them.
    @Test func heldRemoteRowsAreWrittenAgain() throws {
        func remote(_ terminal: String) -> Snapshot.Tab {
            Snapshot.Tab(id: UUID(), remote: Snapshot.RemoteTab(serverPin: "aa11bb22", terminalID: terminal, role: "controller"))
        }
        func session(_ id: UUID, _ tabs: [Snapshot.Tab]) -> Snapshot.Session {
            Snapshot.Session(id: id, title: "S", titleOverride: false, colorIndex: 0, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil,
                             layout: .pane(Snapshot.Pane(id: tabs[0].id, isHidden: false, activeTabID: tabs[0].id, tabs: tabs)))
        }
        let local = Snapshot.Tab(id: UUID()), held = remote("t1"), alone = remote("t2")
        let windowID = UUID(), mixedID = UUID(), remoteID = UUID()
        var snapshot = Snapshot(windows: [Snapshot.Window(id: windowID, sessions: [session(mixedID, [local])])])
        snapshot.windowsWithRemote = [Snapshot.Window(id: windowID, sessions: [session(mixedID, [local, held]), session(remoteID, [alone])])]
        let now = ReminderFixture.anchor
        snapshot.unread = Snapshot.Unread(
            bells: [Snapshot.Bell(id: UUID(), tabID: held.id, timestamp: now, message: "held"), Snapshot.Bell(id: UUID(), tabID: local.id, timestamp: now, message: "local")],
            reminders: [Snapshot.DueReminder(id: UUID(), sessionID: remoteID, note: "look", createdAt: now, dueAt: now, firedAt: now)])

        let closed = relaunched(snapshot, remoteOn: false)
        #expect(closed.bellFeed.entries.map(\.message) == ["local"])
        #expect(closed.firedReminders.items.isEmpty)
        closed.markAllBellsSeen()

        let open = relaunched(try saved(closed), remoteOn: true)
        #expect(open.heldRemoteLayout == nil)
        #expect(open.bellFeed.entries.map(\.message) == ["held"])
        #expect(open.session(id: mixedID)?.unseenBellCount == 1)
        #expect(open.firedReminders.items.map(\.note) == ["look"])
        open.markAllBellsSeen()
        open.markAllRemindersRead()
        #expect(try saved(open).unread == nil)
    }

    // MARK: - Reminders

    private func fire(_ b: Before, note: String, by requester: ReminderRequester? = nil) throws -> SessionReminder {
        let reminder = try #require(b.store.setReminder(.after(minutes: 5), note: note, requestedBy: requester, forSessionID: b.waiting.id))
        b.store.fireReminder(ReminderFiring(sessionID: b.waiting.id, reminder: reminder, dueDate: ReminderFixture.anchor.addingTimeInterval(300)))
        #expect(b.store.firedReminders.unseenCount == 1)
        return reminder
    }

    @Test func aDueUnreadReminderSurvives() throws {
        let b = try before()
        let reminder = try fire(b, note: "check CI")
        let after = try relaunched(b.store)
        #expect(after.firedReminders.items == b.store.firedReminders.items)
        #expect(after.firedReminders.unseenSessionIDs == [b.waiting.id])
        #expect(after.firedReminders.items.first?.id == reminder.id)
        #expect(after.session(id: b.waiting.id)?.reminder == nil)
    }

    @Test func aReadReminderIsNotSaved() throws {
        let b = try before()
        _ = try fire(b, note: "check CI")
        b.store.markAllRemindersRead()
        #expect(b.store.firedReminders.items.count == 1)
        #expect(try relaunched(b.store).firedReminders.items.isEmpty)
    }

    @Test func aProgramsReminderKeepsItsRequester() throws {
        let b = try before()
        let requester = ReminderRequester(serverName: "cameron", pin: "aa11")
        _ = try fire(b, note: "check CI", by: requester)
        #expect(try relaunched(b.store).firedReminders.items.first?.requestedBy == requester)
    }

    /// One due Reminder per Session: the one that came due while Batty was
    /// closed is the later one. The same Reminder in both places is one too.
    @Test(arguments: [false, true])
    func aReminderDueWhileAwayReplacesIt(isTheSame: Bool) throws {
        let b = try before()
        let old = try fire(b, note: "old")
        let due = SessionReminder(id: isTheSame ? old.id : UUID(), createdAt: ReminderFixture.anchor.addingTimeInterval(-600),
                                  target: .instant(ReminderFixture.anchor.addingTimeInterval(-60)), note: "new")
        b.waiting.reminder = due
        let after = try relaunched(b.store)
        #expect(after.firedReminders.items.map(\.id) == [due.id])
        #expect(after.firedReminders.items.map(\.note) == ["new"])
        #expect(after.firedReminders.unseenCount == 1)
    }

    @Test func aNewPendingReminderComesBackBesideTheDueOne() throws {
        let b = try before()
        _ = try fire(b, note: "due")
        let pending = try #require(b.store.setReminder(.after(minutes: 15), note: "next", forSessionID: b.waiting.id))
        let after = try relaunched(b.store)
        #expect(after.firedReminders.items.map(\.note) == ["due"])
        #expect(after.session(id: b.waiting.id)?.reminder?.id == pending.id)
    }
}
