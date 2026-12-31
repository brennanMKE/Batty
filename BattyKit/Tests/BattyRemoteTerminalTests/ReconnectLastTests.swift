// ReconnectLastTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

@MainActor
struct ReconnectLastTests {
    private typealias R = RemoteRelaunch

    @Test func fallsBackToNewestDisconnected() async throws {
        let (f, _) = await R.fixture(listing: [R.own("new", inputAt: 90), R.own("old", inputAt: 10)])
        defer { f.tearDown() }
        let target = try #require(f.store.reconnectLastTarget())
        #expect(target.terminalID == "new")
        #expect(target.role == .controller)
        #expect(target.server.pin == "aa11")
        let tab = try #require(f.store.reconnectLastRemoteTerminal(in: f.window))
        #expect(f.requests.count == 1)
        #expect(f.requests.last?.1 == .restore(terminalID: "new", savedRole: .controller))
        #expect(f.requests.last?.0.pin == "aa11")
        #expect(tab.remote?.terminalID == "new")
    }

    @Test func disabledWithNothingToReconnect() async throws {
        let (f, _) = await R.fixture(listing: [
            R.own("held", inputAt: 50, controller: "Joe's Mac"),
            R.own("ended", inputAt: 40, state: .exited(code: 0)),
            R.own("theirs", inputAt: 30, mine: false),
            R.own("agent", inputAt: 20, purpose: .agent),
        ])
        defer { f.tearDown() }
        #expect(f.store.reconnectLastTarget() == nil)
        #expect(f.store.reconnectLastRemoteTerminal(in: f.window) == nil)
        #expect(f.requests.isEmpty)
    }

    @Test func prefersLastClosedTabOverDisconnected() async throws {
        let (f, _) = await R.fixture(listing: [R.own("new", inputAt: 90)])
        defer { f.tearDown() }
        let server = try #require(f.store.remoteTerminalRegistry.serverRef(pin: "aa11"))
        f.store.lastClosedRemoteTab = ClosedRemoteTab(server: server, terminalID: "closed", role: .observer)
        #expect(f.store.reconnectLastTarget()?.terminalID == "closed")
        _ = try #require(f.store.reconnectLastRemoteTerminal(in: f.window))
        #expect(f.requests.last?.1 == .restore(terminalID: "closed", savedRole: .observer))
        #expect(f.store.lastClosedRemoteTab == nil)
        _ = try #require(f.store.reconnectLastRemoteTerminal(in: f.window))
        #expect(f.requests.last?.1 == .restore(terminalID: "new", savedRole: .controller))
        #expect(f.requests.count == 2)
    }

    @Test func selectsOpenTabInsteadOfReopening() async throws {
        let (f, _) = await R.fixture(listing: [R.own("new", inputAt: 90)])
        defer { f.tearDown() }
        let server = try #require(f.store.remoteTerminalRegistry.serverRef(pin: "aa11"))
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "new", role: .observer), channel: FakeRemoteChannel(), clock: TestClock())
        let open = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        f.firstPane.activeTabID = f.firstPane.tabs[0].id
        #expect(f.store.reconnectLastTarget() == nil, "a Tab here shows it, so it isn't disconnected")
        let shown = try #require(f.store.reconnectRemoteTerminal(server: server, terminalID: "new", role: .controller, in: f.window))
        #expect(shown === open)
        #expect(f.firstPane.activeTabID == open.id)
        #expect(f.requests.isEmpty)
    }

    @Test func nothingWithTheGateClosed() async throws {
        let (f, _) = await R.fixture(listing: [R.own("new", inputAt: 90)])
        defer { f.tearDown() }
        #expect(f.store.reconnectLastTarget() != nil)
        f.store.remoteServerDirectory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults)
        #expect(f.store.reconnectLastTarget() == nil)
        #expect(f.store.reconnectLastRemoteTerminal(in: f.window) == nil)
        #expect(f.store.remotePaletteReconnects().isEmpty)
        #expect(f.requests.isEmpty)
    }

    // MARK: - A terminal in another Window (#1149)

    private func observeActivations(_ f: RemoteCreateFixture) -> () -> [WindowID] {
        final class Box { var ids: [WindowID] = [] }
        let box = Box()
        f.store.windowActivationObserver = { box.ids.append($0.id) }
        return { box.ids }
    }

    @Test func showingARemoteTerminalOpenInAnotherWindowBringsThatWindowForward() async throws {
        let (f, _) = await R.fixture(listing: [R.own("new", inputAt: 90)])
        defer { f.tearDown() }
        let server = try #require(f.store.remoteTerminalRegistry.serverRef(pin: "aa11"))
        let other = f.store.openWindowRuntime(for: WindowID())
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "new", role: .observer), channel: FakeRemoteChannel(), clock: TestClock())
        _ = try #require(f.store.openRemoteTerminal(spec, inPaneID: other.selectedSession!.tree.focusedPaneID))
        let activated = observeActivations(f)
        _ = f.store.reconnectRemoteTerminal(server: server, terminalID: "new", role: .controller, in: f.window)
        #expect(activated() == [other.id])
    }

    @Test func showingARemoteTerminalOpenInThisWindowActivatesNothing() async throws {
        let (f, _) = await R.fixture(listing: [R.own("new", inputAt: 90)])
        defer { f.tearDown() }
        let server = try #require(f.store.remoteTerminalRegistry.serverRef(pin: "aa11"))
        _ = f.store.openWindowRuntime(for: WindowID())
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "new", role: .observer), channel: FakeRemoteChannel(), clock: TestClock())
        let open = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        f.firstPane.activeTabID = f.firstPane.tabs[0].id
        let activated = observeActivations(f)
        _ = f.store.reconnectRemoteTerminal(server: server, terminalID: "new", role: .controller, in: f.window)
        #expect(f.firstPane.activeTabID == open.id)
        #expect(activated().isEmpty)
    }

    /// The Pane that last showed it is in the other Window.
    @Test func reattachingIntoAnotherWindowsSessionBringsThatWindowForward() async throws {
        let (f, _) = await R.fixture(listing: [R.own("new", inputAt: 90)])
        defer { f.tearDown() }
        let server = try #require(f.store.remoteTerminalRegistry.serverRef(pin: "aa11"))
        let other = f.store.openWindowRuntime(for: WindowID())
        let pane = try #require(other.selectedSession?.focusedTerminalPane)
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "new", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())
        let shown = try #require(f.store.openRemoteTerminal(spec, inPaneID: pane.id))
        f.store.closeTab(id: shown.id)
        #expect(f.store.remoteReconnectPlacement(pin: "aa11", terminalID: "new", labels: nil, in: f.window) == .rememberedPane(paneID: pane.id), "precondition")
        let activated = observeActivations(f)
        let tab = try #require(f.store.reconnectRemoteTerminal(server: server, terminalID: "new", role: .controller, in: f.window))
        #expect(pane.activeTabID == tab.id)
        #expect(activated() == [other.id])
    }
}
