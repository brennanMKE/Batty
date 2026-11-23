// TabEditXPCTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

@MainActor
struct TabRenameXPCTests {
    private let testDefaults = TestDefaults()

    @Test func renameSetsTitleOverride() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let tab = store.sessions[0].tree.allPanes[0].tabs[0]
        let reply = EditVerbsTestSupport.reply(store.tabRenameForXPC(TabRenameRequest(tabID: tab.id, title: "Logs")))
        #expect(tab.titleOverride == "Logs")
        #expect(reply?.title == "Logs")
    }

    @Test func resetClearsTitleOverride() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let tab = store.sessions[0].tree.allPanes[0].tabs[0]
        tab.titleOverride = "Logs"
        _ = EditVerbsTestSupport.reply(store.tabRenameForXPC(TabRenameRequest(tabID: tab.id, title: nil)))
        #expect(tab.titleOverride == nil)
    }

    @Test func unknownTabExits4() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        #expect(EditVerbsTestSupport.failure(store.tabRenameForXPC(TabRenameRequest(tabID: UUID(), title: "X"))) == "unknown tab id")
    }
}

@MainActor
struct TabCloseXPCTests {
    private let testDefaults = TestDefaults()

    @Test func closesOnlyThatTab() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let pane = store.sessions[0].tree.allPanes[0]
        let kept = pane.tabs[0]
        let closing = pane.addTab()
        #expect(store.closeTabForXPC(id: closing.id) == .closed(paneClosed: false, sessionClosed: false))
        #expect(pane.tabs.map(\.id) == [kept.id])
    }

    @Test func lastTabInPaneCollapsesThePane() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = store.sessions[0]
        let first = session.tree.allPanes[0]
        session.tree.splitFocusedPane(direction: .horizontal)
        #expect(store.closeTabForXPC(id: first.tabs[0].id) == .closed(paneClosed: true, sessionClosed: false))
        #expect(session.tree.allPanes.count == 1)
        #expect(!session.tree.allPanes.contains { $0.id == first.id })
    }

    @Test func lastTabInSessionRemovesTheSession() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let target = try #require(store.addSession(title: "Target"))
        #expect(store.closeTabForXPC(id: target.tree.allPanes[0].tabs[0].id) == .closed(paneClosed: true, sessionClosed: true))
        #expect(!store.sessions.contains { $0.id == target.id })
    }

    @Test func busyTabIsRefused() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let pane = store.sessions[0].tree.allPanes[0]
        let busy = pane.addTab()
        busy.needsConfirmCloseOverride = true
        #expect(store.closeTabForXPC(id: busy.id) == .needsConfirmation)
        #expect(pane.tabs.contains { $0.id == busy.id })
    }

    @Test func appsLastTabIsRefused() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let only = store.sessions[0].tree.allPanes[0].tabs[0]
        #expect(store.closeTabForXPC(id: only.id) == .refusedLastTab)
        #expect(store.sessions.count == 1)
    }

    @Test func unknownTabExits4() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        #expect(store.closeTabForXPC(id: UUID()) == .unknownTab)
    }
}
