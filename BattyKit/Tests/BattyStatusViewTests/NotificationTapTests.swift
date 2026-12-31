// NotificationTapTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Where a click on a banner goes when its Bell Feed row, or the Reminder it
/// was scheduled for, is no longer there (#1160). Payloads are built from the
/// `userInfo` the notifier sends; nothing reaches Notification Center.
@MainActor
final class NotificationTapTests {
    private let testDefaults = TestDefaults()

    @MainActor deinit { testDefaults.tearDown() }

    private struct Fixture {
        let store: AppStateStore
        let window: WindowRuntime
        let other: SessionRuntime
        var tab: TabRuntime { other.focusedPaneAnyKind.activeTab! }

        /// Rings `tab`, visits it and goes back to the first Session.
        @MainActor
        func ringAndVisit(_ tab: TabRuntime) throws -> NotificationTapPayload {
            store.requestDesktopNotification(in: tab, title: "", body: "Claude needs your permission")
            let entry = try #require(store.bellFeed.entries.first { $0.tabID == tab.id })
            store.jumpToBellEntry(entry)
            window.selectSessionFromSidebar(id: window.sessions[0].id)
            #expect(store.bellFeed.entries.isEmpty, "precondition: the row is gone")
            return NotificationTapPayload(userInfo: BellNotifier.bellUserInfo(for: entry))
        }
    }

    private func makeFixture(notifier: BellNotifying? = nil) -> Fixture {
        let store = AppStateStore(notifier: notifier, preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { false }
        store.keyWindowProvider = { nil }
        let window = store.windows[0]
        let other = window.addSession(title: "claude")
        window.selectedSessionID = window.sessions[0].id
        return Fixture(store: store, window: window, other: other)
    }

    // MARK: - Bells

    @Test func clickingABannerStillOpensItsTabAfterTheRowIsGone() throws {
        let f = makeFixture()
        let payload = try f.ringAndVisit(f.tab)
        #expect(f.store.notificationTapRoute(for: payload) == .openTab(f.tab.id))
        f.store.handleNotificationTap(payload)
        #expect(f.window.selectedSessionID == f.other.id)
    }

    @Test func aTabBehindAnotherIsSelected() throws {
        let f = makeFixture()
        let pane = f.other.focusedPaneAnyKind
        let rang = pane.tabs[0]
        let front = pane.addTab()
        let payload = try f.ringAndVisit(rang)
        pane.activeTabID = front.id
        f.store.handleNotificationTap(payload)
        #expect(f.window.selectedSessionID == f.other.id)
        #expect(pane.activeTabID == rang.id)
    }

    @Test func aClosedTabsBannerOpensItsSession() throws {
        let f = makeFixture()
        let pane = f.other.focusedPaneAnyKind
        let closing = pane.addTab()
        let payload = try f.ringAndVisit(closing)
        f.store.closeTab(id: closing.id)
        #expect(f.store.notificationTapRoute(for: payload) == .openSession(f.other.id))
        f.store.handleNotificationTap(payload)
        #expect(f.window.selectedSessionID == f.other.id)
    }

    @Test func aClosedSessionsBannerOnlyActivates() throws {
        let f = makeFixture()
        let payload = try f.ringAndVisit(f.tab)
        f.store.removeSession(id: f.other.id)
        #expect(f.store.notificationTapRoute(for: payload) == .activateOnly)
        f.store.handleNotificationTap(payload)
        #expect(f.window.selectedSessionID == f.window.sessions[0].id)
    }

    @Test func aTabInAHiddenPaneIsShown() throws {
        let f = makeFixture()
        let rang = f.tab
        let pane = f.other.focusedPaneAnyKind
        let payload = try f.ringAndVisit(rang)
        f.window.selectedSessionID = f.other.id
        _ = try #require(f.store.splitPane(id: pane.id, direction: .horizontal))
        f.window.hidePane(id: pane.id)
        f.window.selectedSessionID = f.window.sessions[0].id
        #expect(pane.isHidden, "precondition")
        f.store.handleNotificationTap(payload)
        #expect(!pane.isHidden)
        #expect(f.other.tree.focusedPaneID == pane.id)
        #expect(f.window.selectedSessionID == f.other.id)
    }

    @Test func aTabInAnotherWindowBringsThatWindow() throws {
        let f = makeFixture()
        let second = f.store.openWindowRuntime(for: WindowID())
        let payload = try f.ringAndVisit(f.tab)
        let selectedInSecond = second.selectedSessionID
        var activated: [WindowID] = []
        f.store.windowActivationObserver = { activated.append($0.id) }
        f.store.handleNotificationTap(payload)
        #expect(activated == [f.window.id])
        #expect(f.window.selectedSessionID == f.other.id)
        #expect(second.selectedSessionID == selectedInSecond)
    }

    @Test func aLiveRowWinsOverTheIds() throws {
        let f = makeFixture()
        f.store.requestDesktopNotification(in: f.tab, title: "", body: "Claude needs your permission")
        let entry = try #require(f.store.bellFeed.entries.first)
        #expect(f.store.notificationTapRoute(for: NotificationTapPayload(userInfo: BellNotifier.bellUserInfo(for: entry))) == .jumpToEntry(entry.id))
    }

    @Test func aFootprintBannerOnlyActivates() {
        let f = makeFixture()
        let payload = NotificationTapPayload(userInfo: [BellNotifier.entryIdUserInfoKey: UUID().uuidString])
        #expect(f.store.notificationTapRoute(for: payload) == .activateOnly)
    }

    // MARK: - Reminders

    @Test func openSessionOnAScheduledReminderOpensTheSession() throws {
        let notifier = SpyReminderNotifier()
        let f = makeFixture(notifier: notifier)
        let reminder = try #require(f.store.setReminder(.after(minutes: 5), note: "check", forSessionID: f.other.id))
        let scheduled = try #require(notifier.scheduled[ScheduledReminderNotification.identifier(for: reminder.id)])
        // The banner's Session is what counts, not what the store still knows.
        f.store.cancelReminder(forSessionID: f.other.id)

        let payload = NotificationTapPayload(userInfo: scheduled.userInfo, actionIdentifier: ReminderNotification.openAction)
        #expect(f.store.notificationTapRoute(for: payload) == .openReminderSession(f.other.id))
        f.store.handleNotificationTap(payload)
        #expect(f.window.selectedSessionID == f.other.id)
    }

    /// Its banner has the Reminder's id only. After a relaunch the Reminder is
    /// still pending, or was recorded as fired while Batty was gone.
    @Test(arguments: [false, true])
    func aReminderScheduledByAnOlderBattyStillOpensItsSession(fired: Bool) throws {
        let f = makeFixture(notifier: SpyReminderNotifier())
        let id: UUID
        if fired {
            id = UUID()
            let now = Date()
            f.store.firedReminders.record(FiredReminder(
                id: id, sessionID: f.other.id, windowID: f.window.id.value, note: nil, createdAt: now, dueAt: now, firedAt: now))
        } else {
            id = try #require(f.store.setReminder(.after(minutes: 5), note: "check", forSessionID: f.other.id)).id
        }
        let payload = NotificationTapPayload(userInfo: [ScheduledReminderNotification.reminderIDUserInfoKey: id.uuidString])
        #expect(f.store.notificationTapRoute(for: payload) == .openReminderSession(f.other.id))
        f.store.handleNotificationTap(payload)
        #expect(f.window.selectedSessionID == f.other.id)
    }
}
