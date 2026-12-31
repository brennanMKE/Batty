// BellIntakeTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattyKitTestSupport

/// BEL and OSC 9/777 reach the Bell Feed from the libghostty delegate
/// callback itself, with no view re-render in between (#0561).
@MainActor
final class BellIntakeTests {
    private let testDefaults = TestDefaults()

    @MainActor deinit { testDefaults.tearDown() }

    private func makeStore() -> AppStateStore {
        let store = AppStateStore(preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { true }
        return store
    }

    /// Splits the selected Session; the original Pane is left unfocused.
    private func unfocusedTab(_ store: AppStateStore) -> (SessionRuntime, PaneRuntime, TabRuntime) {
        let session = store.sessions[0]
        store.selectedSessionID = session.id
        let original = session.tree.allPanes[0]
        session.tree.splitFocusedPane(direction: .horizontal)
        #expect(session.tree.focusedPaneID != original.id, "precondition: the bell Pane is unfocused")
        return (session, original, original.tabs[0])
    }

    @Test func belFromAnUnfocusedTabThroughTheDelegateAddsAnUnseenEntry() {
        let store = makeStore()
        let (session, pane, tab) = unfocusedTab(store)
        store.wireBellReporting(for: tab)

        tab.terminalDelegate.terminalDidRingBell()

        #expect(store.bellFeed.entries.count == 1)
        let entry = store.bellFeed.entries.first
        #expect(entry?.seen == false)
        #expect(entry?.tabID == tab.id)
        #expect(entry?.paneID == pane.id)
        #expect(entry?.sessionID == session.id)
        #expect(entry?.timestamp == tab.lastBellAt)
        #expect(tab.bellCount == 1)
        #expect(tab.unseenBellCount == 1)
        #expect(pane.unseenBellCount == 1)
        #expect(session.unseenBellCount == 1)
    }

    @Test func belIsRoutedBeforeTheTerminalStatePublishLands() async {
        let store = makeStore()
        let (_, _, tab) = unfocusedTab(store)
        store.wireBellReporting(for: tab)

        tab.terminalDelegate.terminalDidRingBell()

        #expect(tab.terminal.bellCount == 0, "precondition: libghostty-spm's publish is still pending")
        #expect(store.bellFeed.entries.count == 1)

        await awaitTerminalStatePublish { tab.terminal.bellCount == 1 }
        #expect(store.bellFeed.entries.count == 1)
        #expect(tab.bellCount == 1)
    }

    @Test func oscFromAnUnfocusedTabThroughTheDelegateAddsAnEntryWithItsMessage() {
        let store = makeStore()
        let (session, pane, tab) = unfocusedTab(store)
        store.wireBellReporting(for: tab)

        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: "Build", body: "Succeeded")

        #expect(store.bellFeed.entries.count == 1)
        #expect(store.bellFeed.entries.first?.message == "Build: Succeeded")
        #expect(store.bellFeed.entries.first?.seen == false)
        #expect(tab.unseenBellCount == 1)
        #expect(pane.unseenBellCount == 1)
        #expect(session.unseenBellCount == 1)
    }

    @Test func twoDifferentOSCNotificationsEachAddAnEntry() {
        let store = makeStore()
        let (_, _, tab) = unfocusedTab(store)
        store.wireBellReporting(for: tab)

        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: "CI", body: "one")
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: "CI", body: "two")

        #expect(store.bellFeed.entries.count == 2)
        #expect(tab.bellCount == 2)
    }

    /// "needs your permission" right after "Done", from a program in the helper
    /// (#1174). libghostty would tell only of the first.
    @Test func theSecondNotificationInASecondIsInTheFeed() async throws {
        let store = makeStore()
        let (session, pane, _) = unfocusedTab(store)
        let transport = FakeTransport()
        let tab = TabRuntime(hostBridgeFactory: HostBridgeFactory { id, inputs in HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: transport) })
        try #require(session.tree.splitPane(id: pane.id, direction: .vertical, tabs: [tab], movesFocus: false, isSessionSelected: true) != nil)
        tab.hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.output(Data("\u{1B}]9;Done\u{07}\u{1B}]9;needs your permission\u{07}".utf8)))
        // What the surface makes of the same output.
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: "", body: "Done")
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(store.bellFeed.entries.map(\.message) == ["needs your permission", "Done"])
        #expect(store.bellFeed.entries.map(\.repeatCount) == [1, 1])
        #expect(tab.unseenBellCount == 2)
    }

    @Test func focusedTabBelThroughTheDelegateWhileActiveAddsNoEntryButCounts() {
        let store = makeStore()
        let session = store.sessions[0]
        store.selectedSessionID = session.id
        let tab = session.focusedPaneAnyKind.activeTab!
        store.wireBellReporting(for: tab)

        tab.terminalDelegate.terminalDidRingBell()

        #expect(store.bellFeed.entries.isEmpty)
        #expect(tab.bellCount == 1)
        #expect(store.bellDecisionHistory.records.count == 1)
    }

    @Test func bellsRungBeforeTheTabJoinsAPaneAreRoutedWhenItDoes() {
        let store = makeStore()
        let (session, pane, _) = unfocusedTab(store)
        let tab = TabRuntime()

        for _ in 0..<3 { tab.terminalDelegate.terminalDidRingBell() }
        #expect(tab.bellCount == 3)
        #expect(store.bellFeed.entries.isEmpty)

        #expect(session.tree.splitPane(id: pane.id, direction: .vertical, tabs: [tab], movesFocus: false, isSessionSelected: true) != nil)

        #expect(store.bellDecisionHistory.records.count == 3)
        #expect(store.bellFeed.entries.count == 1)
        #expect(store.bellFeed.entries.first?.repeatCount == 3)
    }

    @Test func wiringTwiceDoesNotDoubleCount() {
        let store = makeStore()
        let (_, _, tab) = unfocusedTab(store)
        store.wireBellReporting(for: tab)
        store.wireBellReporting(for: tab)

        tab.terminalDelegate.terminalDidRingBell()

        #expect(store.bellFeed.entries.count == 1)
        #expect(tab.bellCount == 1)
    }

    @Test func bellFromATabNoWindowLocatesCountsButAddsNoEntry() {
        let store = makeStore()
        let stray = TabRuntime()
        store.wireBellReporting(for: stray)

        stray.terminalDelegate.terminalDidRingBell()

        #expect(stray.bellCount == 1)
        #expect(store.bellFeed.entries.isEmpty)
    }

    // MARK: - --notify command exit (#0709)

    /// Splits off a `--notify` command Pane, then focuses the original one.
    private func notifyTab(_ store: AppStateStore, command: String = "deploy.sh") throws -> (SessionRuntime, PaneRuntime, TabRuntime) {
        let session = store.sessions[0]
        store.selectedSessionID = session.id
        let original = session.tree.allPanes[0]
        let newPaneID = try #require(store.splitPane(id: original.id, direction: .horizontal, command: command, notifyOnExit: true))
        let pane = try #require(session.tree.allPanes.first { $0.id == newPaneID })
        return (session, pane, pane.tabs[0])
    }

    private func reportExit(_ tab: TabRuntime, status: String, store: AppStateStore) throws {
        var token: UUID?
        if case let .wrapper(armed, _) = tab.pendingExitNotice { token = armed }
        store.wireBellReporting(for: tab)
        tab.sendExitReport(token: try #require(token), status: status)
    }

    @Test func commandExitFromAnUnfocusedTabAddsOneEntryNamingTheStatus() throws {
        let store = makeStore()
        let (session, pane, tab) = try notifyTab(store)
        session.tree.focusedPaneID = session.tree.allPanes[0].id
        #expect(session.tree.focusedPaneID != pane.id, "precondition: the command Pane is unfocused")

        try reportExit(tab, status: "3", store: store)

        #expect(store.bellFeed.entries.count == 1)
        #expect(store.bellFeed.entries.first?.message == "deploy.sh exited 3")
        #expect(store.bellFeed.entries.first?.tabID == tab.id)
        #expect(store.bellFeed.entries.first?.paneID == pane.id)
    }

    @Test func commandExitOnTheFocusedTabWhileActiveAddsNoEntry() throws {
        let store = makeStore()
        let (session, pane, tab) = try notifyTab(store)
        session.tree.focusedPaneID = pane.id

        try reportExit(tab, status: "0", store: store)

        #expect(store.bellFeed.entries.isEmpty)
        #expect(tab.lastBellMessage == "deploy.sh exited 0")
    }

    @Test func commandExitInAMutedSessionAddsNoEntry() throws {
        let store = makeStore()
        let (session, _, tab) = try notifyTab(store)
        session.tree.focusedPaneID = session.tree.allPanes[0].id
        session.notificationsMuted = true

        try reportExit(tab, status: "1", store: store)

        #expect(store.bellFeed.entries.isEmpty)
    }
}
