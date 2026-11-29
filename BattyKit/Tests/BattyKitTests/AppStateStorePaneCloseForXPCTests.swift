// AppStateStorePaneCloseForXPCTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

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
}
