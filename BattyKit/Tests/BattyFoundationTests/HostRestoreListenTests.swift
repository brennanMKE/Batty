// HostRestoreListenTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattyKitTestSupport
import Foundation
import HostProtocol
import Testing

/// After a relaunch, the Tabs nobody has looked at yet hear their programs'
/// bells and notifications (#1156).
@MainActor
final class HostRestoreListenTests {
    private let testDefaults = TestDefaults()
    private let client = HostClient(opener: FailingOpener(), protocolVersion: HostProtocolVersion.current)
    private let coordinator = HostRestoreCoordinator(clock: TestClock())
    private let store: AppStateStore
    private var transports: [UUID: FakeTransport] = [:]
    /// Each attach, as it reaches a transport.
    private let attached = AsyncMailbox<UUID>()

    init() {
        store = AppStateStore(preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { true }
    }

    @MainActor deinit { testDefaults.tearDown() }

    private func restoredTab() -> TabRuntime {
        let id = UUID()
        let transport = FakeTransport(keepsRunningAfterQuit: true)
        let attached = attached
        transport.duringAttach = { attached.put(id) }
        transports[id] = transport
        let factory = HostBridgeFactory { id, inputs in HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: transport, mode: .restore) }
        return coordinator.makeTab(HostLayoutSnapshot.Tab(id: id), factory: factory)
    }

    /// A Session of `count` restored Tabs in one Pane, not selected.
    private func session(_ count: Int = 1) throws -> (SessionRuntime, [TabRuntime]) {
        let tabs = (0..<count).map { _ in restoredTab() }
        let id = UUID()
        store.windows[0].adoptRecoveredSession(id: id, paneID: UUID(), tabs: tabs, folder: nil)
        return (try #require(store.windows[0].sessions.first { $0.id == id }), tabs)
    }

    private func running(_ tabs: [TabRuntime]) -> [HostSessionInfo] {
        tabs.map { HostSessionInfo(id: $0.id, pid: 7, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 1), state: .running) }
    }

    private func apply(_ tabs: [TabRuntime]) {
        coordinator.apply(running(tabs), client: client, store: store)
    }

    /// Whatever a bridge handed to the main queue has run.
    private func mainTurn() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    private func emit(_ event: TransportEvent, _ tab: TabRuntime) async {
        transports[tab.id]?.emit(event)
        await mainTurn()
    }

    @Test func fiftyTabsAttachTwoAtATimeAndMakeNoTerminalView() async throws {
        let (_, tabs) = try session(50)
        apply(tabs)
        #expect(attached.buffered == tabs.prefix(2).map(\.id))
        for (index, tab) in tabs.enumerated() {
            guard let id = await attached.next() else {
                Issue.record("Tab \(index) never attached")
                return
            }
            #expect(id == tab.id)
            #expect(attached.buffered.count <= 1)
            // Every other one can't be attached, which doesn't stop the rest.
            transports[tab.id]?.emit(index.isMultiple(of: 2) ? .attached : .failed("no"))
        }
        await mainTurn()
        #expect(attached.buffered.isEmpty)
        for tab in tabs {
            #expect(transports[tab.id]?.calls == [.attach(tab.id)])
            #expect(!TerminalHostStore.shared.hasTerminalView(forTabID: tab.id))
        }
    }

    @Test func theTabOnScreenGoesLast() throws {
        let (session, tabs) = try session(3)
        store.windows[0].setSelectedSession(id: session.id)
        try #require(session.tree.allPanes[0].activeTabID == tabs[0].id)
        apply(tabs)
        #expect(attached.buffered == [tabs[1].id, tabs[2].id])
    }

    @Test func aTabThatHasItsSizeAttachesOnce() throws {
        let (_, tabs) = try session(2)
        tabs[0].hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        apply(tabs)
        #expect(transports[tabs[0].id]?.calls == [.attach(tabs[0].id), .resize(80, 24)])
        #expect(transports[tabs[1].id]?.calls == [.attach(tabs[1].id)])
    }

    @Test func aBellInAnUnshownTabAddsOneUnreadRow() async throws {
        let (session, tabs) = try session()
        apply(tabs)
        await emit(.snapshot(Data("old\u{07}".utf8)), tabs[0])
        await emit(.attached, tabs[0])
        #expect(store.bellFeed.entries.isEmpty)
        await emit(.output(Data("\u{07}\u{07}".utf8)), tabs[0])
        #expect(store.bellFeed.entries.map(\.tabID) == [tabs[0].id])
        #expect(store.bellFeed.entries.map(\.seen) == [false])
        #expect(session.unseenBellCount == 1)
        await emit(.output(Data("\u{1B}]9;need you\u{07}".utf8)), tabs[0])
        #expect(store.bellFeed.entries.first?.seen == false)
    }

    @Test func aHiddenPanesTabListens() async throws {
        let session = store.sessions[0]
        let tab = restoredTab()
        let pane = try #require(session.tree.splitPane(id: session.tree.allPanes[0].id, direction: .horizontal, tabs: [tab], movesFocus: false, isSessionSelected: true))
        store.hidePane(id: pane.id)
        apply([tab])
        await emit(.attached, tab)
        await emit(.output(Data("\u{1B}]9;need you\u{07}".utf8)), tab)
        #expect(store.bellFeed.entries.map(\.message) == ["need you"])
        #expect(pane.isHidden)
    }

    @Test func aMutedSessionsAlertAddsNoRow() async throws {
        let (session, tabs) = try session()
        session.notificationsMuted = true
        apply(tabs)
        await emit(.attached, tabs[0])
        await emit(.output(Data("\u{07}".utf8)), tabs[0])
        #expect(store.bellFeed.entries.isEmpty)
        #expect(tabs[0].bellCount == 1)
    }

    /// Nobody has seen its last output. The Tab is only drawn and told the end
    /// once it is shown.
    @Test func aShellThatEndsUnseenKeepsItsTab() async throws {
        let (session, tabs) = try session(2)
        apply(tabs)
        await emit(.attached, tabs[0])
        await emit(.exited(status: 0, runtimeMilliseconds: 1), tabs[0])
        #expect(session.tree.allPanes[0].tabs.map(\.id) == tabs.map(\.id))
        #expect(transports[tabs[0].id]?.calls == [.attach(tabs[0].id)])
        store.closeTab(id: tabs[0].id)
        #expect(session.tree.allPanes[0].tabs.map(\.id) == [tabs[1].id])
        #expect(transports[tabs[0].id]?.calls.last == .close, "the helper forgets it with the Tab")
    }

    /// Its exit code can still be asked for (#1268).
    @Test func aCommandThatEndsUnseenKeepsItsTab() async throws {
        let (session, tabs) = try session()
        var record = HostLayoutSnapshot.Command()
        record.state = HostLayoutSnapshot.Command.State.running.rawValue
        record.pid = 7
        tabs[0].commandRun.restore(record)
        apply(tabs)
        await emit(.attached, tabs[0])
        await emit(.output(Data("bye".utf8)), tabs[0])
        await emit(.exited(status: 3, runtimeMilliseconds: 1), tabs[0])
        #expect(session.tree.allPanes[0].tabs.map(\.id) == [tabs[0].id])
        guard case .exited(let exitCode, _, _) = tabs[0].commandRun.phase else {
            Issue.record("the end wasn't noticed")
            return
        }
        #expect(exitCode == 3)
    }

    @Test func aTabThatIsClosedMeanwhileGivesItsPlaceAway() async throws {
        let (_, tabs) = try session(3)
        apply(tabs)
        store.closeTab(id: tabs[0].id)
        await mainTurn()
        #expect(attached.buffered == tabs.map(\.id))
    }

    /// A terminal the layout didn't list gets a Tab, which nobody has seen.
    @Test func recoveredTerminalsListen() async throws {
        let opener = SocketPairOpener()
        let client = HostClient(opener: opener, clock: TestClock(), helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current)
        opener.helper.send(.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 4242)))
        client.start()
        let pane = try #require(store.sessions.first?.tree.allPanes.first)
        let placed = UUID(), recovered = UUID()
        func info(_ id: UUID, pane: UUID) -> HostSessionInfo {
            HostSessionInfo(id: id, pid: 7, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 1), state: .running, clientMetadata: HostClientPlacement(paneID: pane, sessionID: nil).encoded())
        }
        coordinator.apply([info(placed, pane: pane.id), info(recovered, pane: UUID())], client: client, store: store)
        client.send(.listSessions)
        var seen: [HostMessage] = []
        while let message = await opener.helper.next() {
            if case .listSessions = message { break }
            if case .hello = message { continue }
            seen.append(message.withoutStream)
        }
        #expect(seen == [.restoreComplete(claimed: [placed, recovered]), .attach(sessionID: placed), .attach(sessionID: recovered)])
        withExtendedLifetime(client) {}
    }
}
