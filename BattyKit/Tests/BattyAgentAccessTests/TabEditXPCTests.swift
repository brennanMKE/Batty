// TabEditXPCTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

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

    @Test func renameWithoutATabWhenAStatusViewIsFocusedFailsNoTabToTarget() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = store.sessions[0]
        let terminal = session.focusedPaneAnyKind
        let statusResult = session.tree.splitPane(id: terminal.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
        let status = try #require(statusResult)
        #expect(session.tree.focusedPaneID == status.id)

        #expect(EditVerbsTestSupport.failure(store.tabRenameForXPC(TabRenameRequest(tabID: nil, title: "X"))) == "no tab to target")
        #expect(terminal.tabs[0].titleOverride == nil)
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

    @Test func closeReplyCountsTheTabsRemovedBellFeedRows() async throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let pane = store.sessions[0].tree.allPanes[0]
        let kept = pane.tabs[0]
        let closing = pane.addTab()
        store.seedBellRow(tabID: closing.id)
        store.seedBellRow(tabID: closing.id, seen: true)
        let keptRow = store.seedBellRow(tabID: kept.id)

        let response = await AppXPCService.editVerbResponse(verb: XPCVerb.tabClose, payload: try JSONEncoder().encode(TabCloseRequest(tabID: closing.id)), store: store)

        #expect(response.ok)
        let reply = try JSONDecoder().decode(TabCloseReply.self, from: try #require(response.payload))
        #expect(reply.removedBellCount == 2)
        #expect(reply.removedUnreadBellCount == 1)
        #expect(store.bellFeed.entries.map(\.id) == [keptRow.id])
    }

    @Test func refusedCloseRemovesNoBellRows() async throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let pane = store.sessions[0].tree.allPanes[0]
        let busy = pane.addTab()
        busy.needsConfirmCloseOverride = true
        let row = store.seedBellRow(tabID: busy.id)

        let response = await AppXPCService.editVerbResponse(verb: XPCVerb.tabClose, payload: try JSONEncoder().encode(TabCloseRequest(tabID: busy.id)), store: store)

        #expect(response.ok == false)
        #expect(store.bellFeed.entries.map(\.id) == [row.id])
    }

    @Test func closeWithoutATabWhenAStatusViewIsFocusedFailsNoTabToTargetAndClosesNothing() async throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = store.sessions[0]
        let terminal = session.focusedPaneAnyKind
        let statusResult = session.tree.splitPane(id: terminal.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
        let status = try #require(statusResult)
        #expect(session.tree.focusedPaneID == status.id)
        let tabCounts = session.tree.allPanes.map(\.tabs.count)

        let response = await AppXPCService.editVerbResponse(verb: XPCVerb.tabClose, payload: try JSONEncoder().encode(TabCloseRequest(tabID: nil)), store: store)

        #expect(response.ok == false)
        #expect(response.error == "no tab to target")
        #expect(session.tree.allPanes.map(\.tabs.count) == tabCounts)
    }

    @Test func closingATabWhoseCommandIsRunningIsRefused() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let pane = store.sessions[0].tree.allPanes[0]
        let busy = pane.addTab(command: "make watch")
        busy.startWrappedCommand()
        #expect(busy.commandRun.phase.isRunning)
        #expect(store.closeTabForXPC(id: busy.id) == .needsConfirmation)
        #expect(pane.tabs.contains { $0.id == busy.id })
    }

    @Test func closingATabWhoseCommandIsPendingCloses() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let pane = store.sessions[0].tree.allPanes[0]
        let tab = pane.addTab(command: "make watch")
        #expect(tab.commandRun.phase == .pending)
        #expect(store.closeTabForXPC(id: tab.id) == .closed(paneClosed: false, sessionClosed: false))
        #expect(!pane.tabs.contains { $0.id == tab.id })
    }

    @Test func closingATabWhoseCommandExitedCloses() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let pane = store.sessions[0].tree.allPanes[0]
        let tab = pane.addTab(command: "make watch")
        tab.startWrappedCommand()
        try tab.reportWrappedExit("0")
        #expect(!tab.commandRun.phase.isRunning)
        #expect(store.closeTabForXPC(id: tab.id) == .closed(paneClosed: false, sessionClosed: false))
    }

    @Test func forceClosesATabWhoseCommandIsRunning() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let pane = store.sessions[0].tree.allPanes[0]
        let busy = pane.addTab(command: "make watch")
        busy.startWrappedCommand()
        #expect(busy.commandRun.phase.isRunning)
        #expect(store.closeTabForXPC(id: busy.id, force: true) == .closed(paneClosed: false, sessionClosed: false))
        #expect(!pane.tabs.contains { $0.id == busy.id })
    }

    @Test func forceStillRefusesTheAppsLastTab() {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let only = store.sessions[0].tree.allPanes[0].tabs[0]
        #expect(store.closeTabForXPC(id: only.id, force: true) == .refusedLastTab)
        #expect(store.sessions.count == 1)
    }

    @Test func aRefusedCloseKeepsTheTabsBellRows() async throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let pane = store.sessions[0].tree.allPanes[0]
        let busy = pane.addTab(command: "make watch")
        busy.startWrappedCommand()
        #expect(busy.commandRun.phase.isRunning)
        let row = store.seedBellRow(tabID: busy.id)

        let response = await AppXPCService.editVerbResponse(verb: XPCVerb.tabClose, payload: try JSONEncoder().encode(TabCloseRequest(tabID: busy.id)), store: store)

        #expect(response.ok == false)
        #expect(response.error == "tab is running make watch; pass --force (MCP force: true) to end it and close")
        #expect(store.bellFeed.entries.map(\.id) == [row.id])
    }

    @Test func tabCloseRequestWithoutForceDecodesAsNotForced() throws {
        let id = UUID()
        let request = try JSONDecoder().decode(TabCloseRequest.self, from: Data(#"{"tabID":"\#(id.uuidString)"}"#.utf8))
        #expect(request.tabID == id)
        #expect(request.force == nil)
    }
}

extension TabCloseXPCTests {
    @Test func forcedCloseReplyNamesTheEndedCommand() async throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let busy = store.sessions[0].tree.allPanes[0].addTab(command: "make watch")
        busy.startWrappedCommand()
        #expect(busy.commandRun.command == "make watch")

        let response = await AppXPCService.editVerbResponse(verb: XPCVerb.tabClose, payload: try JSONEncoder().encode(TabCloseRequest(tabID: busy.id, force: true)), store: store)

        let reply = try JSONDecoder().decode(TabCloseReply.self, from: try #require(response.payload))
        #expect(reply.endedCommand == "make watch")
    }

    @Test func forcedCloseOfAnIdleTabOmitsEndedCommand() async throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let pane = store.sessions[0].tree.allPanes[0]
        let plain = pane.addTab()
        let pending = pane.addTab(command: "make watch")
        #expect(!pending.commandRun.phase.isRunning)

        for tab in [plain, pending] {
            let response = await AppXPCService.editVerbResponse(verb: XPCVerb.tabClose, payload: try JSONEncoder().encode(TabCloseRequest(tabID: tab.id, force: true)), store: store)
            let payload = try #require(response.payload)
            #expect(try JSONDecoder().decode(TabCloseReply.self, from: payload).endedCommand == nil)
            #expect(!String(decoding: payload, as: UTF8.self).contains("endedCommand"))
        }
    }
}
