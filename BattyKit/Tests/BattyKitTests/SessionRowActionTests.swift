// SessionRowActionTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit

/// A Session row of the real Sidebar: its context menu, which is never opened,
/// and what selecting it does to its bells and its Reminder.
@MainActor
struct SessionRowActionTests {
    private let testDefaults = TestDefaults()

    private func withRow(_ body: @MainActor (SessionDetailFixture, SessionSidebarOutlineView, SessionRuntime) async throws -> Void) async throws {
        let store = AppStateStore(
            notifier: SpyBellNotifier(), preferences: testDefaults.defaults, reminderClock: TestClock(now: ReminderFixture.anchor),
            reminderCalendar: { ReminderFixture.calendar() })
        store.isBattyActiveProvider = { false }
        let fixture = SessionDetailFixture(store: store) { _, window in
            window.addSession()
            window.addSession()
            window.selectSession(at: 0)
        }
        defer { fixture.tearDown() }
        await fixture.probe.settleConverged()
        await fixture.probe.settleConverged()
        let outline = try #require(fixture.probe.allViews().compactMap { $0 as? SessionSidebarOutlineView }.first)
        try await body(fixture, outline, fixture.windowRuntime.sessions[1])
    }

    /// The menu of the row once it offers `item`. On a busy Mac SwiftUI can
    /// take up a change after the window has settled.
    private func menu(
        of session: SessionRuntime, offering item: String, in outline: SessionSidebarOutlineView, _ fixture: SessionDetailFixture
    ) async throws -> NSMenu {
        let row = outline.row(forItem: session)
        let cell = try #require(outline.view(atColumn: 0, row: row, makeIfNecessary: false))
        let frame = outline.convert(outline.rect(ofRow: row), to: nil)
        let click = try rightClick(at: CGPoint(x: frame.midX, y: frame.midY), in: fixture.probe.window)
        await fixture.probe.pump(until: { cell.menu(for: click)?.titles.contains(item) == true })
        return try #require(cell.menu(for: click))
    }

    @Test func theMenuCancelsTheReminderOfItsOwnRow() async throws {
        try await withRow { fixture, outline, session in
            let store = fixture.store
            let before = try await menu(of: session, offering: "Remind Me\u{2026}", in: outline, fixture)
            #expect(!before.titles.contains("Cancel Reminder"))
            let other = fixture.windowRuntime.sessions[0]
            for target in [session, other] { try #require(store.setReminder(.after(minutes: 5), forSessionID: target.id) != nil) }

            let pending = try await menu(of: session, offering: "Cancel Reminder", in: outline, fixture)
            #expect(pending.titles.contains("Edit Reminder\u{2026}"))
            #expect(!pending.titles.contains("Remind Me\u{2026}"))
            try pending.choose("Cancel Reminder")
            #expect(session.reminder == nil)
            #expect(other.reminder != nil, "the selected Session's Reminder stays")
        }
    }

    @Test func theMenuClosesItsOwnRowWithItsReminder() async throws {
        try await withRow { fixture, outline, session in
            let store = fixture.store, window = fixture.windowRuntime
            let others = window.sessions.filter { $0 !== session }.map(\.id)
            try #require(store.setReminder(.after(minutes: 5), forSessionID: session.id) != nil)
            try await menu(of: session, offering: "Close", in: outline, fixture).choose("Close")
            #expect(window.sessions.map(\.id) == others)
            #expect(store.reminderScheduler.pendingCount == 0)
        }
    }

    @Test func theMenuMutesItsOwnRowAndUnmutesIt() async throws {
        try await withRow { fixture, outline, session in
            let store = fixture.store
            @MainActor func notify(_ title: String) {
                store.recordCLINotification(tabID: session.focusedPaneAnyKind.activeTabID, title: title, body: nil, playSound: false)
            }
            try await menu(of: session, offering: "Mute Notifications", in: outline, fixture).choose("Mute Notifications")
            #expect(session.notificationsMuted)
            #expect(!fixture.windowRuntime.sessions[0].notificationsMuted)
            notify("muted")
            #expect(store.bellFeed.entries.isEmpty)

            try await menu(of: session, offering: "Unmute Notifications", in: outline, fixture).choose("Unmute Notifications")
            #expect(!session.notificationsMuted)
            #expect(store.bellFeed.entries.isEmpty)
            notify("unmuted")
            #expect(store.bellFeed.entries.map(\.message) == ["unmuted"])
        }
    }

    @Test func selectingARowClearsItsBellsAndItsFiredReminder() async throws {
        try await withRow { fixture, outline, session in
            let store = fixture.store, other = fixture.windowRuntime.sessions[2]
            for target in [session, other] {
                store.recordCLINotification(tabID: target.focusedPaneAnyKind.activeTabID, title: target.title, body: nil, playSound: false)
                store.firedReminders.record(FiredReminder(
                    id: UUID(), sessionID: target.id, windowID: fixture.windowRuntime.id.value, note: nil,
                    createdAt: ReminderFixture.anchor, dueAt: ReminderFixture.anchor, firedAt: ReminderFixture.anchor))
            }
            await fixture.probe.settleConverged()
            outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: session)), byExtendingSelection: false)
            #expect(store.selectedSessionID == session.id)
            #expect(store.bellFeed.entries.map(\.sessionID) == [other.id])
            #expect(store.firedReminders.items.map(\.sessionID) == [other.id])
        }
    }
}
