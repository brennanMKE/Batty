// RemoteReconnectPlacementTests.swift

import AppKit
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

@MainActor
struct RemoteReconnectPlacementTests {
    static let server = RemoteServerRef(pin: "aa11", name: "gordon")

    /// Newer than any save unless `created` says otherwise, so its position label can be trusted.
    static func listed(_ id: String, _ labels: [String: String], tags: [String] = [], title: String? = nil, created: Date = .distantFuture) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", createdAt: created, columns: 80, rows: 24, labels: labels, tags: tags, description: title)
    }

    static func slotTab(_ session: SessionRuntime, _ slot: String) -> (PaneRuntime, TabRuntime)? {
        for pane in session.tree.allPanes {
            if let tab = pane.tabs.first(where: { $0.remoteBridge?.projectSlot?.labels[ProjectSlotRequest.slotLabel] == slot }) {
                return (pane, tab)
            }
        }
        return nil
    }

    static func pane(of tabID: UUID, in store: AppStateStore) -> PaneRuntime? {
        store.windows.flatMap(\.sessions).flatMap(\.tree.allPanes).first { $0.tabs.contains { $0.id == tabID } }
    }

    @Test func fillsMissingProjectSlot() throws {
        let f = try RemoteProjectFixture(plainSession: true)
        defer { f.tearDown() }
        let session = try f.open()
        let window = try f.window(of: session)
        let (buildPane, _) = try #require(Self.slotTab(session, "0.0"))
        let (_, src) = try #require(Self.slotTab(session, "0.1"))
        f.store.closeTab(id: src.id)
        #expect(Self.slotTab(session, "0.1") == nil)
        let plain = try #require(window.sessions.first { $0.id != session.id })
        window.selectedSessionID = plain.id
        let labels = [ProjectSlotRequest.projectLabel: f.project.id.uuidString.lowercased(), ProjectSlotRequest.slotLabel: "0.1"]
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "t9", listed: Self.listed("t9", labels, title: "src"), in: window) == .fillSlot(paneID: buildPane.id, replacing: nil))
        let tab = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "t9", listed: Self.listed("t9", labels, title: "src"), request: .attach(terminalID: "t9", role: .controller), in: window))
        #expect(Self.pane(of: tab.id, in: f.store)?.id == buildPane.id)
        #expect(f.requests.last?.1 == .attach(terminalID: "t9", role: .controller))
        #expect(window.selectedSessionID == session.id)
    }

    @Test func replacesStoppedProjectSlotInPlace() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let session = try f.open()
        let window = try f.window(of: session)
        let (pane, old) = try #require(Self.slotTab(session, "0.1"))
        let oldIndex = try #require(pane.tabs.firstIndex { $0.id == old.id })
        old.remote?.apply(RemoteTerminalSnapshot(terminalID: "old", connection: .stopped(.refused("busy"))))
        let before = f.store.lastClosedRemoteTab
        let labels = [ProjectSlotRequest.projectLabel: f.project.id.uuidString.lowercased(), ProjectSlotRequest.slotLabel: "0.1"]
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "old", listed: Self.listed("old", labels, title: "src"), in: window) == .fillSlot(paneID: pane.id, replacing: old.id))
        let tab = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "old", listed: Self.listed("old", labels, title: "src"), request: .attach(terminalID: "old", role: .controller), in: window))
        #expect(pane.tabs.firstIndex { $0.id == tab.id } == oldIndex)
        #expect(!pane.tabs.contains { $0.id == old.id })
        #expect(f.store.lastClosedRemoteTab == before)
    }

    @Test func usesOpenProjectSession() throws {
        let f = try RemoteProjectFixture(plainSession: true)
        defer { f.tearDown() }
        let session = try f.open()
        let window = try f.window(of: session)
        let projectPane = try #require(session.focusedTerminalPane)
        let plain = try #require(window.sessions.first { $0.id != session.id })
        window.selectedSessionID = plain.id
        #expect(window.selectedSession?.id == plain.id)
        let labels = [ProjectSlotRequest.projectLabel: f.project.id.uuidString.lowercased()]
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "t2", listed: Self.listed("t2", labels), in: window) == .projectSession(paneID: projectPane.id))
        let tab = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "t2", listed: Self.listed("t2", labels), request: .attach(terminalID: "t2", role: .observer), in: window))
        #expect(Self.pane(of: tab.id, in: f.store)?.id == projectPane.id)
        #expect(window.selectedSessionID == session.id)
    }

    @Test func liveSlotUsesOpenProjectSession() throws {
        let f = try RemoteProjectFixture(plainSession: true)
        defer { f.tearDown() }
        let session = try f.open()
        let window = try f.window(of: session)
        let projectPane = try #require(session.focusedTerminalPane)
        let plain = try #require(window.sessions.first { $0.id != session.id })
        window.selectedSessionID = plain.id
        let labels = [ProjectSlotRequest.projectLabel: f.project.id.uuidString.lowercased(), ProjectSlotRequest.slotLabel: "0.1"]
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "t2", listed: Self.listed("t2", labels), in: window) == .projectSession(paneID: projectPane.id))
    }

    @Test func usesRememberedPaneWhenItExists() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let paneA = f.firstPane
        let paneB = f.tree.splitFocusedPane(direction: .horizontal)
        f.store.remoteTerminalRegistry.noteCreated(pin: "aa11", terminalID: "t1")
        let shown = try #require(f.store.openRemoteTerminal(f.store.remoteTabSpecFactory(Self.server, .attach(terminalID: "t1", role: .controller)), inPaneID: paneB.id))
        shown.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller)))
        f.store.closeTab(id: shown.id)
        #expect(f.store.remoteTerminalRegistry.own["aa11"]?.first?.lastPaneID == paneB.id)
        f.window.focusPane(id: paneA.id)
        #expect(f.store.sessions[0].focusedTerminalPane?.id == paneA.id)
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "t1", listed: Self.listed("t1", [:]), in: f.window) == .rememberedPane(paneID: paneB.id))
        let tab = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "t1", listed: Self.listed("t1", [:]), request: .attach(terminalID: "t1", role: .controller), in: f.window))
        #expect(paneB.tabs.contains { $0.id == tab.id })
    }

    @Test func fallsBackToFocusedPane() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let paneA = f.firstPane
        _ = f.tree.splitFocusedPane(direction: .horizontal)
        f.window.focusPane(id: paneA.id)
        f.store.remoteTerminalRegistry.noteCreated(pin: "aa11", terminalID: "t1")
        f.store.remoteTerminalRegistry.noteLastPane(pin: "aa11", terminalID: "t1", paneID: UUID())
        #expect(f.store.remoteTerminalRegistry.lastPaneID(pin: "aa11", terminalID: "t1") != nil)
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "t1", listed: Self.listed("t1", [:]), in: f.window) == .focusedPane(paneID: paneA.id))
        let tab = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "t1", listed: Self.listed("t1", [:]), request: .attach(terminalID: "t1", role: .controller), in: f.window))
        #expect(paneA.tabs.contains { $0.id == tab.id })
    }

    @Test func projectNotOpenFallsThrough() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let sessions = f.store.sessions.count
        let labels = [ProjectSlotRequest.projectLabel: UUID().uuidString.lowercased(), ProjectSlotRequest.slotLabel: "0.0"]
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "t1", listed: Self.listed("t1", labels), in: f.window) == .focusedPane(paneID: f.firstPane.id))
        _ = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "t1", listed: Self.listed("t1", labels), request: .attach(terminalID: "t1", role: .controller), in: f.window))
        #expect(f.store.sessions.count == sessions)
    }

    // MARK: - After the layout changed (#1023)

    private func labels(_ f: RemoteProjectFixture, slot: String) -> [String: String] {
        [ProjectSlotRequest.projectLabel: f.project.id.uuidString.lowercased(), ProjectSlotRequest.slotLabel: slot]
    }

    @Test func fillsTheTaggedTabAfterAReorder() throws {
        let f = try RemoteProjectFixture(plainSession: true, panes: RemoteProjectTabIdentityTests.threeTabs)
        defer { f.tearDown() }
        let session = try f.open()
        let window = try f.window(of: session)
        let pane = session.tree.allPanes[0]
        let ids = try #require(f.store.projectStore.project(id: f.project.id)).layout.tabIDs
        var saved = try #require(f.store.projectStore.project(id: f.project.id))
        saved.layout.root = saved.layout.root.mappingPanes { slot, stored in
            var stored = stored
            if slot == 0 { stored.tabs.reverse() }
            return stored
        }
        try f.store.projectStore.upsert(saved)
        // C's terminal was created at slot 0.2, which A has now.
        let terminal = Self.listed("c", labels(f, slot: "0.2"), tags: [BelfryTerminalTags.tab(ids[2])], created: .distantPast)
        let live = pane.tabs[2]
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "c", listed: terminal, in: window) == .projectSession(paneID: pane.id), "C's Tab is live")
        live.remote?.apply(RemoteTerminalSnapshot(terminalID: "c", connection: .stopped(.released)))
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "c", listed: terminal, in: window) == .fillSlot(paneID: pane.id, replacing: live.id))
        let reopened = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "c", listed: terminal, request: .attach(terminalID: "c", role: .controller), in: window))
        #expect(pane.tabs.map(\.projectTab?.tabID) == ids)
        #expect(pane.tabs.last?.id == reopened.id)
    }

    @Test func fillsBesideTabsOfTheSameSavedPaneAfterASplit() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let session = try f.open()
        let window = try f.window(of: session)
        let ids = try #require(f.store.projectStore.project(id: f.project.id)).layout.tabIDs
        let (buildPane, _) = try #require(Self.slotTab(session, "0.0"))
        let (_, src) = try #require(Self.slotTab(session, "0.1"))
        f.store.closeTab(id: src.id)
        let other = try #require(session.tree.allPanes.last)
        window.focusPane(id: other.id)
        let terminal = Self.listed("src", labels(f, slot: "2.0"), tags: [BelfryTerminalTags.tab(ids[1])], created: .distantPast)
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "src", listed: terminal, in: window) == .fillSlot(paneID: buildPane.id, replacing: nil))
        let gone = Self.listed("gone", labels(f, slot: "0.1"), tags: [BelfryTerminalTags.tab(UUID())])
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "gone", listed: gone, in: window) == .projectSession(paneID: other.id), "its Tab is no longer saved")
    }

    @Test func unsafeSlotOpensInTheProjectsSession() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let session = try f.open()
        let window = try f.window(of: session)
        let (_, src) = try #require(Self.slotTab(session, "0.1"))
        f.store.closeTab(id: src.id)
        let other = try #require(session.tree.allPanes.last)
        window.focusPane(id: other.id)
        let old = Self.listed("old", labels(f, slot: "0.1"), title: "src", created: .distantPast)
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "old", listed: old, in: window) == .projectSession(paneID: other.id))
        let tab = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "old", listed: old, request: .attach(terminalID: "old", role: .controller), in: window))
        #expect(tab.projectTab == nil)
    }
}
