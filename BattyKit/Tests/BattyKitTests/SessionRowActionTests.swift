// SessionRowActionTests.swift

@testable import BattyHostTestSupport
import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// A Session row of the real Sidebar: its context menu, which is never opened,
/// and what selecting it does to its bells and its Reminder.
@MainActor
struct SessionRowActionTests {
    private let testDefaults = TestDefaults()

    private func withRow(_ body: @MainActor (SessionDetailFixture, SessionSidebarOutlineView, SessionRuntime) async throws -> Void) async throws {
        let store = AppStateStore(
            notifier: SpyBellNotifier(), preferences: testDefaults.defaults,
            projectsFileURL: TestTemporaryDirectory.directory("session-row").appendingPathComponent("projects.json"),
            reminderClock: TestClock(now: ReminderFixture.anchor), reminderCalendar: { ReminderFixture.calendar() })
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

    @Test func theMenuOffersResetSymbolOnlyWithASymbolAndNeitherOnAProjectRow() async throws {
        try await withRow { fixture, outline, session in
            let window = fixture.windowRuntime
            let plain = try await menu(of: session, offering: "Set Symbol\u{2026}", in: outline, fixture)
            #expect(!plain.titles.contains("Reset Symbol"))
            window.setSessionSymbol(id: session.id, to: "leaf.fill")
            try await menu(of: session, offering: "Reset Symbol", in: outline, fixture).choose("Reset Symbol")
            #expect(session.sessionSymbolName == nil)

            let project = Project(name: "Board", rootPath: "/tmp", layout: .preset(.singlePane))
            let backed = window.sessions[2]
            try fixture.store.projectStore.upsert(project)
            backed.projectID = project.id
            let menu = try await menu(of: backed, offering: "Edit Project\u{2026}", in: outline, fixture)
            #expect(!menu.titles.contains("Set Symbol\u{2026}") && !menu.titles.contains("Reset Symbol"), "\(menu.titles)")
            #expect(menu.titles.contains("Set Color\u{2026}"))
        }
    }

    @Test func theMenuClearsTheBackgroundOnlyOfARowThatHasOne() async throws {
        try await withRow { fixture, outline, session in
            let own = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.7), other = fixture.windowRuntime.sessions[0]
            let before = try await menu(of: session, offering: "Set Session Background\u{2026}", in: outline, fixture)
            #expect(!before.titles.contains("Clear Session Background"), "\(before.titles)")
            for target in [session, other] { target.setBackgroundOverride(own) }
            try await menu(of: session, offering: "Clear Session Background", in: outline, fixture).choose("Clear Session Background")
            #expect(session.backgroundOverride == nil)
            #expect(other.backgroundOverride == own, "the selected Session's background stays")
        }
    }

    // MARK: - The cells' own content

    private func show(_ cell: AnyView, _ read: (HeaderSnapshot) async throws -> Void) async throws {
        let snapshot = HeaderSnapshot(cell, size: CGSize(width: 260, height: 28))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        try await read(snapshot)
    }

    @Test func aRowShowsItsOwnSessionsNameAndFollowsARename() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults), window = store.windows[0]
        let first = window.sessions[0], second = try #require(store.addSession(title: "Twelve chars"))
        for (session, name) in [(first, first.title), (second, "Twelve chars")] {
            let cell = SessionSidebarView.sessionCell(session: session, store: store, windowRuntime: window, accent: nil) {
                fatalError("no action is chosen")
            }
            try await show(cell) { snapshot in
                #expect(snapshot.texts.map(\.characters) == [name.count], "\(snapshot.texts)")
                guard session === first else { return }
                store.renameSession(id: first.id, to: "Fifteen letters")
                await snapshot.wait { snapshot.text("Fifteen letters") != nil }
                #expect(snapshot.texts.count == 1, "\(snapshot.texts)")
            }
        }
        #expect(second.title == "Twelve chars")
    }

    /// The buttons of a Pane row: Pane Background and the eye.
    @Test func theLastVisiblePanesEyeIsDisabled() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults), window = store.windows[0]
        let session = window.sessions[0], pane = session.tree.allPanes[0]
        let cell = SessionSidebarView.paneCell(pane: pane, session: session, windowRuntime: window, accent: nil, onBackgroundSettings: {})
        try await show(cell) { snapshot in
            /// nil unless both buttons are there.
            @MainActor func isEyeEnabled() -> Bool? { snapshot.buttons.count == 2 ? snapshot.buttons.last?.control.isEnabled : nil }
            #expect(isEyeEnabled() == false, "\(snapshot.buttons)")
            let other = session.tree.splitFocusedPane(direction: .horizontal, inheritingFrom: pane)
            await snapshot.wait { isEyeEnabled() == true }
            window.hidePane(id: other.id)
            await snapshot.wait { isEyeEnabled() == false }
            #expect(!pane.isHidden)
        }
    }

    @Test func onlyATerminalsRowHasAGear() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults), window = store.windows[0]
        let session = window.sessions[0], terminal = session.tree.allPanes[0]
        let made = session.tree.splitPane(id: terminal.id, direction: .horizontal, kind: .systemMetrics, contentFactory: { _ in nil }, isSessionSelected: true)
        let view = try #require(made)
        var opened = 0
        for (pane, buttons) in [(terminal, 2), (view, 1)] {
            let cell = SessionSidebarView.paneCell(pane: pane, session: session, windowRuntime: window, accent: nil) { opened += 1 }
            try await show(cell) { snapshot in
                #expect(snapshot.buttons.count == buttons, "\(pane.kind): \(snapshot.buttons)")
                if pane === terminal { await snapshot.press(try #require(snapshot.buttons.first).control) }
            }
        }
        #expect(opened == 1)
    }

    /// The gear is filled while the Pane, or a Tab in it, has a background of its own.
    @Test func theGearShowsATabsOwnBackground() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults), window = store.windows[0]
        let session = window.sessions[0], pane = session.tree.allPanes[0]
        let cell = SessionSidebarView.paneCell(pane: pane, session: session, windowRuntime: window, accent: nil, onBackgroundSettings: {})
        try await show(cell) { snapshot in
            @MainActor func ink() throws -> Double {
                try ProbePicture(snapshot.probe.root).ink(in: try #require(snapshot.buttons.first).frame)
            }
            let following = try ink()
            #expect(following > 0.02, "no gear")
            pane.tabs[0].setBackgroundOverride(TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.7))
            await snapshot.wait { ((try? ink()) ?? 0) > following + 0.005 }
            pane.tabs[0].setBackgroundOverride(nil)
            await snapshot.wait { (try? ink()) == following }
        }
    }
}
