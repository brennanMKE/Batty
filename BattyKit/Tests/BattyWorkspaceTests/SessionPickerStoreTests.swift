// SessionPickerStoreTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The Session picker over real Windows: which Session counts as the one
/// before, what the rows show, and what choosing one does.
@MainActor
struct SessionPickerStoreTests {
    @MainActor
    final class Fixture {
        let store = AppStateStore()
        let window: WindowRuntime
        let sessions: [SessionRuntime]
        var focused: [UUID] = []
        var activated: [WindowID] = []

        /// `count` Sessions in the first Window, the first selected.
        init(sessions count: Int = 3) {
            window = store.windows[0]
            for index in 1..<max(count, 1) { window.addSession(title: "S\(index)") }
            window.renameSession(id: window.sessions[0].id, to: "S0", remembering: false)
            sessions = window.sessions
            store.keyWindowProvider = { nil }
            store.windowActivationObserver = { [weak self] in self?.activated.append($0.id) }
            recordFocus(on: window)
            window.setSelectedSession(id: sessions[0].id)
            focused.removeAll()
        }

        func recordFocus(on window: WindowRuntime) {
            window.focusTerminal = { [weak self] in self?.focused.append($0.id) }
        }

        func addWindow() -> WindowRuntime {
            let added = store.openWindowRuntime(for: WindowID())
            recordFocus(on: added)
            return added
        }

        func rows(in window: WindowRuntime? = nil, includingTabs: Bool = false) -> [SessionPickerRow] {
            store.sessionPickerRows(in: window ?? self.window, recency: store.sessionRecency.ids, includingTabs: includingTabs)
        }

        /// ⌘K Return.
        func chooseFirst() {
            store.switchToSession(id: rows()[0].id, from: window)
        }
    }

    nonisolated enum Way: CaseIterable, Sendable {
        case sidebar, sidebarPane, number, openQuickly, reminder, cliSession, cliPane, cliTab
    }

    private func go(_ way: Way, to session: SessionRuntime, _ f: Fixture) throws {
        let pane = session.focusedPaneAnyKind
        let tab = try #require(pane.activeTab)
        switch way {
        case .sidebar: f.window.selectSessionFromSidebar(id: session.id)
        case .sidebarPane: f.window.activatePaneFromSidebar(sessionID: session.id, paneID: pane.id)
        case .number: f.window.selectSession(at: try #require(f.window.sessions.firstIndex { $0 === session }))
        case .openQuickly: f.window.jumpToTab(sessionID: session.id, tabID: tab.id)
        case .reminder: f.window.jumpToReminderSession(session.id)
        case .cliSession: f.store.focusSessionForXPC(id: session.id)
        case .cliPane: f.store.focusPaneForXPC(id: pane.id)
        case .cliTab: f.store.focusTabForXPC(id: tab.id)
        }
        #expect(f.window.selectedSessionID == session.id)
    }

    // MARK: - The Session before

    @Test(arguments: Way.allCases)
    func returnGoesBackAndForthHoweverTheUserSwitched(way: Way) throws {
        let f = Fixture()
        try go(way, to: f.sessions[2], f)
        #expect(f.rows().map(\.title) == ["S0", "S1", "S2"])
        f.chooseFirst()
        #expect(f.window.selectedSessionID == f.sessions[0].id)
        f.chooseFirst()
        #expect(f.window.selectedSessionID == f.sessions[2].id)
    }

    @Test func aNewSessionGoesBackToTheOneItWasMadeFrom() {
        let f = Fixture()
        f.window.addSession(title: "New")
        #expect(f.rows().first?.title == "S0")
        #expect(f.rows().last?.title == "New")
    }

    @Test func aSelectionInAnotherWindowCountsOnceTheUserGoesThere() throws {
        let f = Fixture()
        let other = f.addWindow()
        let added = other.addSession(title: "Other")
        #expect(!f.store.sessionRecency.ids.contains(added.id), "it happened behind the user's Window")
        f.store.contentWindowBecameKey(other.id)
        #expect(f.store.sessionRecency.ids.first == added.id)
        f.store.contentWindowBecameKey(f.window.id)
        #expect(f.rows().first?.title == "Other")
    }

    @Test func aClosedSessionLeavesTheListWhileThePickerIsOpen() {
        let f = Fixture()
        f.window.selectSession(at: 1)
        f.window.selectSession(at: 2)
        let opened = f.store.sessionRecency.ids
        let first = f.rows()[0]
        #expect(first.title == "S1")
        f.window.removeSession(id: first.id)
        #expect(!f.store.sessionRecency.ids.contains(first.id))
        #expect(f.store.sessionPickerRows(in: f.window, recency: opened, includingTabs: false).map(\.title) == ["S0", "S2"])

        f.focused.removeAll()
        f.store.switchToSession(id: first.id, from: f.window)
        #expect(f.window.selectedSessionID == f.sessions[2].id, "a choice that lost the race does nothing")
        #expect(f.focused.isEmpty && f.activated.isEmpty)
    }

    @Test func closingAWindowForgetsItsSessions() {
        let f = Fixture()
        let other = f.addWindow()
        f.store.contentWindowBecameKey(other.id)
        #expect(f.store.sessionRecency.ids.first == other.selectedSessionID)
        other.tearDownForWindowClose()
        f.store.removeWindow(id: other.id)
        #expect(Set(f.store.sessionRecency.ids).isSubset(of: f.sessions.map(\.id)))
        #expect(f.rows().count == 3)
    }

    // MARK: - Choosing

    @Test func choosingFocusesTheSessionsFocusedPane() throws {
        let f = Fixture()
        let target = f.sessions[1]
        target.tree.splitFocusedPane(direction: .horizontal)
        let tab = try #require(target.focusedPaneAnyKind.activeTab)
        f.focused.removeAll()
        f.store.switchToSession(id: target.id, from: f.window)
        #expect(f.window.selectedSessionID == target.id)
        #expect(f.focused == [tab.id])
        #expect(f.activated.isEmpty, "its Window is in front already")
    }

    @Test func choosingTheOnlySessionGivesItTheKeyboard() throws {
        let f = Fixture(sessions: 1)
        #expect(f.rows().map(\.title) == ["S0"])
        #expect(f.rows()[0].isCurrent)
        f.chooseFirst()
        #expect(f.window.selectedSessionID == f.sessions[0].id)
        #expect(f.focused == [try #require(f.sessions[0].focusedPaneAnyKind.activeTab).id])
    }

    /// The Session is the selected one of its Window or not.
    @Test(arguments: [true, false])
    func choosingInAnotherWindowSelectsFocusesAndBringsItForward(isSelectedThere: Bool) throws {
        let f = Fixture()
        let other = f.addWindow()
        let target = other.addSession(title: "Target")
        if !isSelectedThere { other.selectSession(at: 0) }
        f.focused.removeAll()
        f.store.switchToSession(id: target.id, from: f.window)
        #expect(other.selectedSessionID == target.id)
        #expect(f.window.selectedSessionID == f.sessions[0].id)
        #expect(f.focused == [try #require(target.focusedPaneAnyKind.activeTab).id])
        #expect(f.activated == [other.id])
    }

    @Test func choosingReadsTheSessionsBells() throws {
        let f = Fixture()
        f.store.ringBell(in: try #require(f.sessions[1].focusedPaneAnyKind.activeTab), times: 2)
        #expect(f.rows().first { $0.title == "S1" }?.unseenBellCount == 2)
        f.store.switchToSession(id: f.sessions[1].id, from: f.window)
        #expect(f.rows().first { $0.title == "S1" }?.unseenBellCount == 0)
    }

    // MARK: - Rows

    @Test func rowsOfAnotherWindowNameIt() {
        let f = Fixture()
        let other = f.addWindow()
        other.addSession(title: "Front")
        let rows = f.rows()
        #expect(rows.count == 5)
        #expect(rows.filter { $0.windowTitle == "Front" }.count == 2)
        #expect(rows.filter { $0.windowTitle == nil }.map(\.title) == ["S2", "S1", "S0"], "S2 was made after S1")
        #expect(rows.filter(\.isCurrent).map(\.title) == ["S0"], "the one selected in the other Window isn't where the user is")
    }

    @Test func aRowShowsTheFocusedTabsFolderSymbolAndColor() throws {
        let f = Fixture(sessions: 1)
        let session = f.window.addSession(title: "Web", workingDirectory: "/Users/me/src/web")
        f.window.setSessionColor(id: session.id, to: SessionColor.allCases.count - 1, remembering: false)
        session.sessionSymbolName = "globe"
        let row = try #require(f.store.sessionPickerRows(in: f.window, recency: [], includingTabs: false, homeDirectory: "/Users/me").first { $0.id == session.id })
        #expect(row.detail == "~/src/web")
        #expect(row.systemName == "globe")
        #expect(row.color == session.sessionColor)
        #expect(row.color == SessionColor.allCases.last)
        #expect(row.tabTitles.isEmpty, "read only for a search")
    }

    @Test func aSearchFindsATabByItsTitle() throws {
        let f = Fixture()
        let tab = try #require(f.sessions[2].focusedTerminalPane?.addTab())
        tab.titleOverride = "deploy logs"
        let found = SessionPicker.filter(f.rows(includingTabs: true), query: "logs")
        #expect(found.map(\.title) == ["S2"])
        #expect(found.first?.detail == "Tab: deploy logs")
    }

    @Test func theStructuralTabOfAViewPaneIsNotFound() throws {
        let f = Fixture()
        let session = f.sessions[1]
        f.window.selectSession(at: 1)
        f.window.createPane(kind: .systemMetrics, direction: .horizontal)
        #expect(session.focusedTerminalPane == nil)
        let row = try #require(f.rows(includingTabs: true).first { $0.id == session.id })
        #expect(row.tabTitles.count == 1)
    }
}
