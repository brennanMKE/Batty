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
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "t9", labels: labels, in: window) == .fillSlot(paneID: buildPane.id, replacing: nil))
        let tab = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "t9", labels: labels, request: .attach(terminalID: "t9", role: .controller), in: window))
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
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "old", labels: labels, in: window) == .fillSlot(paneID: pane.id, replacing: old.id))
        let tab = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "old", labels: labels, request: .attach(terminalID: "old", role: .controller), in: window))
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
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "t2", labels: labels, in: window) == .projectSession(paneID: projectPane.id))
        let tab = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "t2", labels: labels, request: .attach(terminalID: "t2", role: .observer), in: window))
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
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "t2", labels: labels, in: window) == .projectSession(paneID: projectPane.id))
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
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "t1", labels: [:], in: f.window) == .rememberedPane(paneID: paneB.id))
        let tab = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "t1", labels: [:], request: .attach(terminalID: "t1", role: .controller), in: f.window))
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
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "t1", labels: [:], in: f.window) == .focusedPane(paneID: paneA.id))
        let tab = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "t1", labels: [:], request: .attach(terminalID: "t1", role: .controller), in: f.window))
        #expect(paneA.tabs.contains { $0.id == tab.id })
    }

    @Test func projectNotOpenFallsThrough() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let sessions = f.store.sessions.count
        let labels = [ProjectSlotRequest.projectLabel: UUID().uuidString.lowercased(), ProjectSlotRequest.slotLabel: "0.0"]
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "t1", labels: labels, in: f.window) == .focusedPane(paneID: f.firstPane.id))
        _ = try #require(f.store.reattachRemoteTerminal(on: Self.server, terminalID: "t1", labels: labels, request: .attach(terminalID: "t1", role: .controller), in: f.window))
        #expect(f.store.sessions.count == sessions)
    }
}
