// HiddenPaneTabSignalTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// A Tab's end, folder and alerts reach the app without its Pane's view, which
/// a hidden Pane doesn't have. Nothing here connects them by hand.
@MainActor
final class HiddenPaneTabSignalTests {
    private let testDefaults = TestDefaults()

    @MainActor deinit { testDefaults.tearDown() }

    private struct Fixture {
        let store: AppStateStore
        let session: SessionRuntime
        let shown: PaneRuntime
        let hidden: PaneRuntime
    }

    private func makeFixture() throws -> Fixture {
        let store = AppStateStore(preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { true }
        let session = store.sessions[0]
        let shown = session.tree.allPanes[0]
        let hiddenID = try #require(store.splitPane(id: shown.id, direction: .horizontal))
        let hidden = try #require(session.tree.allPanes.first { $0.id == hiddenID })
        store.hidePane(id: hiddenID)
        try #require(hidden.isHidden)
        try #require(session.tree.focusedPaneID == shown.id)
        return Fixture(store: store, session: session, shown: shown, hidden: hidden)
    }

    /// `batty tab new --pane <hidden Pane>`.
    private func newTab(_ f: Fixture, command: String? = nil) throws -> TabRuntime {
        guard case .created(_, _, let id) = f.store.newTabForXPC(paneID: f.hidden.id, sourceTabID: nil, command: command, workingDirectory: nil, background: true) else {
            Issue.record("no Tab was made")
            throw CancellationError()
        }
        return try #require(f.hidden.tabs.first { $0.id == id })
    }

    @Test func aBellFromATabMadeInAHiddenPaneReachesTheFeed() throws {
        let f = try makeFixture()
        let tab = try newTab(f, command: "true")
        tab.terminalDelegate.terminalDidRingBell()
        #expect(f.store.bellFeed.entries.map(\.tabID) == [tab.id])
        #expect(f.store.bellFeed.entries.map(\.seen) == [false])
        #expect(f.session.unseenBellCount == 1)
    }

    @Test func everyNotificationFromATabInAHiddenPaneIsKept() throws {
        let f = try makeFixture()
        let tab = try newTab(f)
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: "", body: "Done")
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: "", body: "needs your permission")
        #expect(f.store.bellFeed.entries.compactMap(\.message) == ["needs your permission", "Done"])
    }

    @Test func aTabMadeInAHiddenPaneClosesWhenItsShellEnds() throws {
        let f = try makeFixture()
        let tab = try newTab(f)
        tab.terminal.onClose?(false)
        #expect(!f.hidden.tabs.contains { $0.id == tab.id })
        #expect(f.hidden.tabs.count == 1)
        #expect(f.hidden.isHidden)
    }

    @Test func endingTheLastTabOfAHiddenPaneClosesThePaneAndKeepsTheFocus() throws {
        let f = try makeFixture()
        f.hidden.tabs[0].terminal.onClose?(false)
        #expect(f.session.tree.allPanes.map(\.id) == [f.shown.id])
        #expect(f.session.tree.focusedPaneID == f.shown.id)
        #expect(!f.shown.isHidden)
    }

    @Test func theFolderOfATabInAHiddenPaneNamesIt() throws {
        let f = try makeFixture()
        let tab = try newTab(f)
        tab.terminalDelegate.terminalDidChangeWorkingDirectory("/tmp/elsewhere")
        #expect(tab.workingDirectory == "/tmp/elsewhere")
    }

    @Test func aRestoredHiddenPanesTabsAreConnected() throws {
        let tabs = [HostLayoutSnapshot.Tab(id: UUID()), HostLayoutSnapshot.Tab(id: UUID())]
        let first = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: tabs[0].id, tabs: [tabs[0]])
        let second = HostLayoutSnapshot.Pane(id: UUID(), isHidden: true, activeTabID: tabs[1].id, tabs: [tabs[1]])
        let stored = HostLayoutSnapshot.Session(
            id: UUID(), title: "S", titleOverride: true, colorIndex: 1, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: first.id,
            layout: .split(id: UUID(), direction: .horizontal, ratio: 0.5, first: .pane(first), second: .pane(second)))
        let store = AppStateStore(preferences: testDefaults.defaults, layoutSnapshot: HostLayoutSnapshot(windows: [HostLayoutSnapshot.Window(id: UUID(), sessions: [stored])]))
        let tab = try #require(store.sessions[0].tree.allPanes.first { $0.isHidden }?.tabs.first)
        tab.terminalDelegate.terminalDidRingBell()
        #expect(store.bellFeed.entries.map(\.tabID) == [tab.id])
        tab.terminal.onClose?(false)
        #expect(store.sessions[0].tree.allPanes.map(\.id) == [first.id])
    }

    @Test func everyWayOfMakingATabConnectsIt() throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { true }
        let window = store.windows[0]
        let session = store.sessions[0]
        let tree = session.tree
        let first = tree.allPanes[0]
        var made: [(String, TabRuntime)] = [("the first Session", first.tabs[0])]
        made.append(("split", tree.splitFocusedPane(direction: .horizontal).tabs[0]))
        made.append(("full split", tree.splitFullDimension(direction: .vertical).tabs[0]))
        let split = try #require(store.splitPane(id: first.id, direction: .vertical))
        made.append(("splitPane", try #require(tree.allPanes.first { $0.id == split }?.tabs.first)))
        made.append(("addTab", first.addTab()))
        let remote = RemoteTabSpec(server: RemoteServerRef(pin: "aa11bb22cc33dd44", name: "gordon"), request: .attach(terminalID: "t1", role: .observer), channel: FakeRemoteChannel(), clock: TestClock())
        made.append(("addRemoteTab", try #require(first.addRemoteTab(remote))))
        let adopted = TabRuntime()
        first.adoptRestoredTab(adopted)
        made.append(("a terminal found in the helper", adopted))
        made.append(("new Session", window.addSession().tree.allPanes[0].tabs[0]))
        let project = Project(name: "P", rootPath: FileManager.default.temporaryDirectory.path, color: .violet, layout: .preset(.singlePane))
        let projectTree = try ProjectTreeBuilder.build(project: project, isSessionSelected: false)
        made.append(("a Project's Session", window.addProjectSession(project, tree: projectTree).tree.allPanes[0].tabs[0]))
        made.append(("another Window", store.openWindowRuntime(for: WindowID()).sessions[0].tree.allPanes[0].tabs[0]))
        for (way, tab) in made {
            #expect(tab.terminal.onClose != nil, "\(way)")
            #expect(tab.terminalDelegate.onWorkingDirectoryChange != nil, "\(way)")
            tab.terminalDelegate.terminalDidRingBell()
            #expect(store.bellDecisionHistory.records.contains { $0.tabID == tab.id }, "\(way)")
        }
    }

    @Test func aClosedTabIsReleasedAfterConnecting() async throws {
        let f = try makeFixture()
        weak var released: TabRuntime?
        do {
            let tab = try newTab(f)
            released = tab
            tab.terminal.onClose?(false)
        }
        // Publishes that hold the terminal's state for one main-queue turn.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(released == nil)
    }
}
