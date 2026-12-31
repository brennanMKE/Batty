// AppStateStorePaneCloseForXPCTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct AppStateStorePaneCloseForXPCTests {

    @Test func replyNamesThePaneItsSessionAndItsTabsInOrder() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        _ = session.tree.splitFocusedPane(direction: .horizontal)
        pane.addTab()
        let tabIDs = pane.tabs.map(\.id)
        #expect(tabIDs.count == 2, "precondition: two Tabs")

        guard case .success(let reply) = store.paneCloseForXPC(id: pane.id) else {
            Issue.record("expected success")
            return
        }

        #expect(reply.paneID == pane.id)
        #expect(reply.sessionID == session.id)
        #expect(reply.closedTabIDs == tabIDs)
        #expect(reply.sessionClosed == false)
        #expect(store.sessions.contains { $0.id == session.id })
        #expect(!session.tree.allPanes.contains { $0.id == pane.id })
    }

    @Test func replySaysSessionClosedWhenItWasTheSessionsLastPane() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let first = store.sessions[0]
        let second = try #require(store.addSession(title: "Second"))
        let pane = second.tree.allPanes[0]
        let tabIDs = pane.tabs.map(\.id)

        guard case .success(let reply) = store.paneCloseForXPC(id: pane.id) else {
            Issue.record("expected success")
            return
        }

        #expect(reply.sessionID == second.id)
        #expect(reply.closedTabIDs == tabIDs)
        #expect(reply.sessionClosed == true)
        #expect(!store.sessions.contains { $0.id == second.id })
        #expect(store.sessions.contains { $0.id == first.id })
    }

    @Test func unknownPaneAndLastPaneKeepTheirFailureMessages() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }

        guard case .failure(let unknown) = store.paneCloseForXPC(id: UUID()) else {
            Issue.record("expected failure for an unknown id")
            return
        }
        #expect(unknown == "unknown pane id")

        guard case .failure(let last) = store.paneCloseForXPC(id: store.sessions[0].tree.allPanes[0].id) else {
            Issue.record("expected failure for the app's last pane")
            return
        }
        #expect(last == "refusing to close the app's last pane")
    }

    @Test func replyCountsTheBellFeedRowsTheCloseRemoved() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        let other = session.tree.splitFocusedPane(direction: .horizontal)
        let second = pane.addTab()
        store.seedBellRow(tabID: pane.tabs[0].id)
        store.seedBellRow(tabID: second.id, seen: true)
        let kept = store.seedBellRow(tabID: other.tabs[0].id)
        let closedTabIDs = Set(pane.tabs.map(\.id))

        guard case .success(let reply) = store.paneCloseForXPC(id: pane.id) else {
            Issue.record("expected success")
            return
        }

        #expect(reply.removedBellCount == 2)
        #expect(reply.removedUnreadBellCount == 1)
        #expect(!store.bellFeed.entries.contains { closedTabIDs.contains($0.tabID) })
        #expect(store.bellFeed.entries.map(\.id) == [kept.id])
    }

    @Test func replyReportsZeroRemovedBellsWhenThePaneHadNone() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        let other = session.tree.splitFocusedPane(direction: .horizontal)
        let kept = store.seedBellRow(tabID: other.tabs[0].id)

        guard case .success(let reply) = store.paneCloseForXPC(id: pane.id) else {
            Issue.record("expected success")
            return
        }

        #expect(reply.removedBellCount == 0)
        #expect(reply.removedUnreadBellCount == 0)
        #expect(store.bellFeed.entries.map(\.id) == [kept.id])
    }
}

extension AppStateStorePaneCloseForXPCTests {
    @Test func forcedCloseReplyListsTheEndedCommands() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        _ = session.tree.splitFocusedPane(direction: .horizontal)
        let first = pane.addTab(command: "make watch")
        let second = pane.addTab(command: "npm test")
        first.startWrappedCommand()
        second.startWrappedCommand()

        guard case .success(let reply) = store.paneCloseForXPC(id: pane.id, force: true) else {
            Issue.record("expected success")
            return
        }

        #expect(reply.endedCommands == ["make watch", "npm test"])
    }

    @Test func replyOmitsEndedCommandsWithoutForceOrARunningCommand() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        let other = try #require(session.tree.splitFocusedPane(direction: .horizontal))
        pane.addTab(command: "make watch")

        guard case .success(let forced) = store.paneCloseForXPC(id: pane.id, force: true) else {
            Issue.record("expected success")
            return
        }
        #expect(forced.endedCommands == nil)

        _ = session.tree.splitFocusedPane(direction: .horizontal)
        guard case .success(let plain) = store.paneCloseForXPC(id: other.id) else {
            Issue.record("expected success")
            return
        }
        #expect(plain.endedCommands == nil)
    }

    @Test func nonTerminalPaneReplyOmitsItsPlaceholderTab() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let terminalPane = session.tree.allPanes[0]
        let split = session.tree.splitPane(id: terminalPane.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
        let gitPane = try #require(split)

        guard case .success(let reply) = store.paneCloseForXPC(id: gitPane.id) else {
            Issue.record("expected success")
            return
        }

        #expect(reply.paneID == gitPane.id)
        #expect(reply.closedTabIDs == nil)
    }
}
