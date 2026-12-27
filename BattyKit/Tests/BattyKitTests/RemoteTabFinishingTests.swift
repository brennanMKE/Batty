// RemoteTabFinishingTests.swift

import AppKit
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Shared setup: a live remote Tab on gordon in the fixture's first Pane.
@MainActor
enum RemoteFinishing {
    nonisolated static let server = RemoteServerRef(pin: "aa11", name: "gordon")

    /// This Mac's own terminal by default: the fake channel's ready key and this app's client.
    nonisolated static func info(
        observers: Int, controller: String?, creator: TerminalCreator? = .device(name: "This Mac", keyHash: RemoteTerminalBridgeTests.ackKeyHash), client: String? = "batty"
    ) -> TerminalInfo {
        TerminalInfo(
            id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: controller, observerCount: observers,
            creator: creator, client: client)
    }

    nonisolated static func listing(_ info: TerminalInfo) -> (GatewayCall) -> Result<GatewayReply, GatewayCallError> {
        { call in
            if case .terminals = call { return .success(.terminals([info])) }
            return .success(.done)
        }
    }

    static func openLive(_ f: RemoteCreateFixture, channel: FakeRemoteChannel, role: TerminalRole) async throws -> TabRuntime {
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: role), channel: channel, clock: TestClock())
        let tab = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        let bridge = try #require(tab.remoteBridge)
        bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        let open = try #require(await channel.opens.next())
        open.events(.frame(.replayEnd))
        tab.remote?.apply(bridge.snapshot)
        #expect(tab.remote?.connection == .live(role))
        return tab
    }

    nonisolated static func isTerminate(_ call: GatewayCall) -> Bool {
        if case .terminate = call { true } else { false }
    }

    nonisolated static func isList(_ call: GatewayCall) -> Bool {
        if case .terminals = call { true } else { false }
    }

    /// Answers `.terminals` with `info` and `.info` with a server offering `ifUncontrolled`.
    nonisolated static func serving(_ info: TerminalInfo) -> (GatewayCall) -> Result<GatewayReply, GatewayCallError> {
        { call in
            switch call {
            case .terminals: .success(.terminals([info]))
            case .info: .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: server.pin, capabilities: [ServerCapability.streamIfUncontrolled])))
            default: .success(.done)
            }
        }
    }

    /// Closes a live controller Tab on t1, then reopens it with Reconnect
    /// Last on `channel`; returns the reopened Tab's first stream.
    static func reconnectLastController(_ f: RemoteCreateFixture, channel: FakeRemoteChannel) async throws -> FakeRemoteChannel.Open {
        let tab = try await openLive(f, channel: FakeRemoteChannel(), role: .controller)
        f.store.closeTab(id: tab.id)
        #expect(f.store.lastClosedRemoteTab?.role == .controller)
        f.store.remoteTabSpecFactory = { server, request in
            RemoteTabSpec(server: server, request: request, channel: channel, clock: TestClock())
        }
        let reopened = try #require(f.store.reconnectLastRemoteTerminal(in: f.window))
        try #require(reopened.remoteBridge).handleResize(TerminalGrid(columns: 80, rows: 24))
        return try #require(await channel.opens.next())
    }
}

@MainActor
struct RemoteTabEndTests {
    private let server = RemoteFinishing.server

    @Test func optionCommandWOnLocalTabIsSwallowed() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        #expect(f.store.isShortcutGateOpen(.remoteTerminals))
        let windows = f.store.windows.count
        let sessions = f.window.sessions.count
        let tabs = f.firstPane.tabs.count
        #expect(f.store.requestEndRemoteTerminal(in: f.window) == nil)
        BattyShortcuts.perform(.endRemoteTerminal, in: f.window, appStore: f.store)
        #expect(f.store.windows.count == windows)
        #expect(f.window.sessions.count == sessions)
        #expect(f.firstPane.tabs.count == tabs)
        #expect(f.window.pendingRemoteEnd == nil)
    }

    @Test func endWithNoOtherClientsEndsWithoutConfirmation() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 0, controller: "This Mac")))
        _ = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        let task = try #require(f.store.requestEndRemoteTerminal(in: f.window))
        await task.value
        let call = await channel.calls.next(where: RemoteFinishing.isTerminate)
        #expect(call == .terminate(server.target, id: "t1"))
        #expect(f.window.pendingRemoteEnd == nil)
    }

    @Test func endWithObserverAttachedAsksFirst() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 1, controller: "This Mac")))
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        let task = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        await task.value
        let pending = try #require(f.window.pendingRemoteEnd)
        #expect(pending.others == 1)
        #expect(pending.tabID == tab.id)
        #expect(pending.server == "gordon")
        #expect(!channel.calls.buffered.contains(where: RemoteFinishing.isTerminate))
        f.window.confirmPendingRemoteEnd()
        #expect(f.window.pendingRemoteEnd == nil)
        let call = await channel.calls.next(where: RemoteFinishing.isTerminate)
        #expect(call == .terminate(server.target, id: "t1"))
    }

    @Test func endFromObserverTabCountsControllerAsOther() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 1, controller: "MacBook Pro")))
        _ = try await RemoteFinishing.openLive(f, channel: channel, role: .observer)
        let task = try #require(f.store.requestEndRemoteTerminal(in: f.window))
        await task.value
        #expect(f.window.pendingRemoteEnd?.others == 1)
    }

    @Test func endWhenLookupFailsAsks() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        _ = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        channel.reply { _ in .failure(.other("offline")) }
        let task = try #require(f.store.requestEndRemoteTerminal(in: f.window))
        await task.value
        let pending = try #require(f.window.pendingRemoteEnd)
        #expect(pending.others == nil)
        #expect(pending.message == "Other Macs may be viewing it. Anything running in it will stop.")
    }

    @Test func cancelPendingRemoteEndSendsNothing() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 2, controller: "This Mac")))
        _ = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        let task = try #require(f.store.requestEndRemoteTerminal(in: f.window))
        await task.value
        #expect(f.window.pendingRemoteEnd?.others == 2)
        f.window.cancelPendingRemoteEnd()
        #expect(f.window.pendingRemoteEnd == nil)
        f.window.confirmPendingRemoteEnd()
        #expect(!channel.calls.buffered.contains(where: RemoteFinishing.isTerminate))
    }

    @Test func endTitleHasAnEllipsisOnlyWhenAnotherClientIsKnownToControl() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .observer)
        #expect(f.store.endRemoteTerminalTitle(for: tab) == "End Remote Terminal")
        let control = RemoteControlInfo(controllerName: "MacBook Pro", heldByThisMac: false, creatorIsMine: nil, creatorOnlyByOther: false)
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer), control: control))
        #expect(f.store.endRemoteTerminalTitle(for: tab) == "End Remote Terminal\u{2026}")
        #expect(f.store.endRemoteTerminalTitle(for: f.firstPane.tabs[0]) == "End Remote Terminal")
    }

    @Test(arguments: [0, 1])
    func endDroppedWhenTabClosesDuringLookup(observers: Int) async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: observers, controller: "This Mac")))
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        let task = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        f.store.closeTab(id: tab.id)
        #expect(f.store.remoteEndsInFlight[tab.id] == nil)
        await task.value
        #expect(f.window.pendingRemoteEnd == nil)
        #expect(!channel.calls.buffered.contains(where: RemoteFinishing.isTerminate))
    }

    /// A sheet showing for a Tab with 2 observers on `channel`.
    private func showSheet(_ f: RemoteCreateFixture, channel: FakeRemoteChannel) async throws -> TabRuntime {
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 2, controller: "This Mac")))
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        let task = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        await task.value
        #expect(f.window.pendingRemoteEnd?.tabID == tab.id)
        return tab
    }

    @Test func closeTabWhileSheetShowsDismissesIt() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await showSheet(f, channel: channel)
        f.store.closeTab(id: tab.id)
        #expect(f.window.pendingRemoteEnd == nil)
        #expect(f.store.remoteEndsInFlight[tab.id] == nil)
        f.window.confirmPendingRemoteEnd()
        #expect(f.store.remoteEndsInFlight[tab.id] == nil)
        #expect(!channel.calls.buffered.contains(where: RemoteFinishing.isTerminate))
    }

    @Test func removeSessionWhileSheetShowsDismissesIt() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await showSheet(f, channel: channel)
        let session = try #require(f.window.sessions.first { session in
            session.tree.allPanes.contains { pane in pane.tabs.contains { $0.id == tab.id } }
        })
        f.store.removeSession(id: session.id)
        #expect(f.window.pendingRemoteEnd == nil)
        f.window.confirmPendingRemoteEnd()
        #expect(f.store.remoteEndsInFlight[tab.id] == nil)
        #expect(!channel.calls.buffered.contains(where: RemoteFinishing.isTerminate))
    }

    @Test func confirmAfterTerminalEndedWhileSheetShowsSendsNoTerminate() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 2, controller: "This Mac")))
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: .controller), channel: channel, clock: TestClock())
        let tab = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        let bridge = try #require(tab.remoteBridge)
        bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        let open = try #require(await channel.opens.next())
        open.events(.frame(.replayEnd))
        tab.remote?.apply(bridge.snapshot)
        let task = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        await task.value
        #expect(f.window.pendingRemoteEnd?.tabID == tab.id)

        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        tab.remote?.apply(bridge.snapshot)
        #expect(tab.remote?.connection == .ended(exitCode: 0))
        #expect(f.window.locate(tabID: tab.id) != nil)
        f.window.confirmPendingRemoteEnd()
        #expect(f.store.remoteEndsInFlight[tab.id] == nil)
        #expect(!channel.calls.buffered.contains(where: RemoteFinishing.isTerminate))
    }

    @Test func confirmForAnotherBridgeSendsNoTerminate() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await showSheet(f, channel: channel)
        let shown = try #require(f.window.pendingRemoteEnd)
        f.window.pendingRemoteEnd = PendingRemoteEnd(
            tabID: tab.id, terminalTitle: shown.terminalTitle, server: shown.server, others: shown.others
        )
        f.window.confirmPendingRemoteEnd()
        #expect(f.store.remoteEndsInFlight[tab.id] == nil)
        #expect(!channel.calls.buffered.contains(where: RemoteFinishing.isTerminate))
    }

    @Test func endDoublePressWithNoOtherClientsTerminatesOnce() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 0, controller: "This Mac")))
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        let first = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        let second = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        await first.value
        await second.value
        #expect(channel.calls.buffered.filter(RemoteFinishing.isList).count == 1)
        #expect(channel.calls.buffered.filter(RemoteFinishing.isTerminate).count == 1)
        #expect(f.window.pendingRemoteEnd == nil)
    }

    @Test func endDoublePressWithOthersKeepsTheSheet() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 2, controller: "This Mac")))
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        let first = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        let second = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        await first.value
        await second.value
        let pending = try #require(f.window.pendingRemoteEnd)
        let again = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        await again.value
        #expect(f.window.pendingRemoteEnd?.id == pending.id)
        #expect(channel.calls.buffered.filter(RemoteFinishing.isList).count == 1)

        f.window.confirmPendingRemoteEnd()
        let during = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        await during.value
        #expect(f.window.pendingRemoteEnd == nil)
        #expect(channel.calls.buffered.filter(RemoteFinishing.isList).count == 1)
        #expect(channel.calls.buffered.filter(RemoteFinishing.isTerminate).count == 1)
    }

    @Test func pendingRemoteEndWording() {
        #expect(PendingRemoteEnd.title(terminalTitle: "swift build", server: "gordon") == "End \u{201C}swift build\u{201D} on gordon?")
        #expect(PendingRemoteEnd.message(others: 1) == "1 other viewer will be disconnected, and anything running in it will stop.")
        #expect(PendingRemoteEnd.message(others: 3) == "3 other viewers will be disconnected, and anything running in it will stop.")
    }

    @Test func chipForgetUsesOffersRule() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        #expect(!f.store.remoteTabOffers(for: tab).forget)
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .ended(exitCode: 0)))
        #expect(f.store.remoteTabOffers(for: tab).forget)
    }
}

@MainActor
struct RemoteTabReconnectLastTests {
    private let server = RemoteFinishing.server

    @Test func reconnectLastIsNilUntilARemoteTabCloses() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        #expect(f.store.reconnectLastRemoteTerminal(in: f.window) == nil)
        let tab = try await RemoteFinishing.openLive(f, channel: FakeRemoteChannel(), role: .observer)
        #expect(f.store.lastClosedRemoteTab == nil)
        f.store.closeTab(id: tab.id)
        #expect(f.store.lastClosedRemoteTab == ClosedRemoteTab(server: server, terminalID: "t1", role: .observer))
    }

    @Test func reconnectLastAfterDisconnectReopensInFocusedPaneAsObserverWhenItWasObserver() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let tab = try await RemoteFinishing.openLive(f, channel: FakeRemoteChannel(), role: .observer)
        f.store.closeTab(id: tab.id)
        let reopened = try #require(f.store.reconnectLastRemoteTerminal(in: f.window))
        #expect(f.requests.last?.1 == .restore(terminalID: "t1", savedRole: .observer))
        #expect(f.requests.last?.0.pin == server.pin)
        #expect(f.firstPane.activeTabID == reopened.id)
        #expect(f.store.lastClosedRemoteTab == nil)
        #expect(f.store.reconnectLastRemoteTerminal(in: f.window) == nil)
    }

    @Test func reconnectLastSkipsNonOwnTerminal() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(
            observers: 1, controller: "MacBook Pro", creator: .device(name: "MacBook Pro", keyHash: "ffee"), client: "batty")))
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .observer)
        let bridge = try #require(tab.remoteBridge)
        await bridge.pendingControlLookup?.value
        tab.remote?.apply(bridge.snapshot)
        #expect(tab.remote?.control?.creatorIsMine == false)
        f.store.closeTab(id: tab.id)
        #expect(f.store.lastClosedRemoteTab == nil)
    }

    @Test func reconnectLastRecordsOwnObserverTab() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 1, controller: "MacBook Pro")))
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .observer)
        let bridge = try #require(tab.remoteBridge)
        await bridge.pendingControlLookup?.value
        tab.remote?.apply(bridge.snapshot)
        #expect(tab.remote?.control?.creatorIsMine == true)
        f.store.closeTab(id: tab.id)
        #expect(f.store.lastClosedRemoteTab == ClosedRemoteTab(server: server, terminalID: "t1", role: .observer))
    }

    @Test func reconnectLastKeepsTheControllerRole() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let tab = try await RemoteFinishing.openLive(f, channel: FakeRemoteChannel(), role: .controller)
        f.store.closeTab(id: tab.id)
        #expect(f.store.lastClosedRemoteTab?.role == .controller)
        _ = try #require(f.store.reconnectLastRemoteTerminal(in: f.window))
        #expect(f.requests.last?.1 == .restore(terminalID: "t1", savedRole: .controller))
    }

    @Test func reconnectLastObservesWhenAnotherClientControls() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.serving(RemoteFinishing.info(observers: 0, controller: "MacBook Pro")))
        let open = try await RemoteFinishing.reconnectLastController(f, channel: channel)
        #expect(open.role == .observer)
        #expect(!open.ifUncontrolled)
    }

    @Test func reconnectLastObservesWhenAnotherTabHereControls() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let holder = FakeControlHolder(RemoteControlClaim(pin: server.pin, terminalID: "t1", restoring: false))
        f.store.remoteControl.register(holder)
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.serving(RemoteFinishing.info(observers: 0, controller: nil)))
        let open = try await RemoteFinishing.reconnectLastController(f, channel: channel)
        #expect(open.role == .observer)
        #expect(holder.yieldCount == 0)
        withExtendedLifetime(holder) {}
    }

    @Test func reconnectLastTakesControlWhenNobodyControls() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.serving(RemoteFinishing.info(observers: 0, controller: nil)))
        let open = try await RemoteFinishing.reconnectLastController(f, channel: channel)
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
        #expect(channel.calls.buffered.contains(where: RemoteFinishing.isList))
    }

    @Test func reconnectLastIgnoresEndedAndGoneTabs() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: .controller), channel: channel, clock: TestClock())
        let ended = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        let bridge = try #require(ended.remoteBridge)
        bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        let open = try #require(await channel.opens.next())
        open.events(.frame(.replayEnd))
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        f.store.closeTab(id: ended.id)
        #expect(f.store.lastClosedRemoteTab == nil)

        let goneChannel = FakeRemoteChannel()
        let gone = try await RemoteFinishing.openLive(f, channel: goneChannel, role: .controller)
        goneChannel.reply { _ in .failure(.belfry(.http(status: 404, message: "not found"))) }
        guard case .success = await f.store.endRemoteTerminal(tabID: gone.id) else {
            Issue.record("expected success")
            return
        }
        #expect(!f.store.remoteTabs().contains { $0.id == gone.id })
        #expect(f.store.lastClosedRemoteTab == nil)
    }

    @Test func reconnectLastShowsAlreadyOpenTab() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let closed = try await RemoteFinishing.openLive(f, channel: FakeRemoteChannel(), role: .observer)
        f.store.closeTab(id: closed.id)
        let again = try await RemoteFinishing.openLive(f, channel: FakeRemoteChannel(), role: .observer)
        f.firstPane.activeTabID = f.firstPane.tabs[0].id
        let shown = try #require(f.store.reconnectLastRemoteTerminal(in: f.window))
        #expect(shown === again)
        #expect(f.firstPane.activeTabID == again.id)
        #expect(f.requests.isEmpty)
        #expect(f.store.lastClosedRemoteTab == nil)
    }

    @Test func reconnectLastMakesNoCallUntilChosen() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        let callsBefore = channel.calls.buffered.count
        f.store.closeTab(id: tab.id)
        #expect(f.store.lastClosedRemoteTab != nil)
        #expect(f.requests.isEmpty)
        #expect(channel.opens.buffered.isEmpty)
        #expect(channel.calls.buffered.count == callsBefore)
    }

    @Test func reconnectLastNeedsTheGate() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let tab = try await RemoteFinishing.openLive(f, channel: FakeRemoteChannel(), role: .observer)
        f.store.closeTab(id: tab.id)
        f.store.remoteServerDirectory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults)
        #expect(f.store.reconnectLastRemoteTerminal(in: f.window) == nil)
        #expect(f.requests.isEmpty)
    }
}

@MainActor
struct RemoteCloseSentenceTests {
    @Test func sessionCloseSheetAppendsRemoteSentence() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        f.firstPane.tabs[0].needsConfirmCloseOverride = true
        for _ in 0..<2 {
            let spec = RemoteTabSpec(server: RemoteFinishing.server, request: .attach(terminalID: "t1", role: .observer), channel: FakeRemoteChannel(), clock: TestClock())
            _ = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        }
        f.window.requestRemoveSession(id: f.store.sessions[0].id)
        let request = try #require(f.window.pendingCloseRequest)
        #expect(request.message.hasSuffix(" Its 2 remote terminals keep running."))
        #expect(request.message.contains("has a tab that is still running a process"))
    }

    @Test func sessionWithOnlyRemoteTabsClosesWithoutSheet() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        f.window.addSession()
        let session = f.window.sessions[0]
        let pane = session.tree.allPanes[0]
        pane.tabs[0].needsConfirmCloseOverride = false
        let spec = RemoteTabSpec(server: RemoteFinishing.server, request: .attach(terminalID: "t1", role: .observer), channel: FakeRemoteChannel(), clock: TestClock())
        let remote = try #require(f.store.openRemoteTerminal(spec, inPaneID: pane.id))
        remote.needsConfirmCloseOverride = true
        f.window.requestRemoveSession(id: session.id)
        #expect(f.window.pendingCloseRequest == nil)
        #expect(!f.window.sessions.contains { $0.id == session.id })
    }

    @Test func closeOtherTabsSheetAppendsRemoteSentence() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let keeper = f.firstPane.tabs[0]
        let busy = f.firstPane.addTab(workingDirectory: f.folder)
        busy.needsConfirmCloseOverride = true
        let spec = RemoteTabSpec(server: RemoteFinishing.server, request: .attach(terminalID: "t1", role: .observer), channel: FakeRemoteChannel(), clock: TestClock())
        _ = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        f.window.requestCloseOtherTabs(paneID: f.firstPane.id, keepingTabID: keeper.id)
        let request = try #require(f.window.pendingCloseRequest)
        #expect(request.message.hasSuffix(" The remote terminal keeps running."))
    }

    @Test func remoteSentenceCounts() {
        #expect(WindowRuntime.remoteKeepRunningSentence(count: 0, scope: .session) == nil)
        #expect(WindowRuntime.remoteKeepRunningSentence(count: 1, scope: .session) == "Its remote terminal keeps running.")
        #expect(WindowRuntime.remoteKeepRunningSentence(count: 3, scope: .tabs) == "The 3 remote terminals keep running.")
    }
}

/// Pure: the chip's glyph, tint and tooltips.
@MainActor
struct RemoteTabChipTests {
    private func model(_ connection: RemoteConnectionState, control: RemoteControlInfo? = nil) -> RemoteTabModel {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: connection, control: control))
        return model
    }

    @Test func chipHelpNamesServerAtEveryState() {
        let fresh = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        let states: [RemoteConnectionState] = [
            .live(.controller), .live(.observer), .reconnecting(attempt: 1), .unreachable,
            .stopped(.gone), .ended(exitCode: 0),
        ]
        let helps = [fresh.chipIndicator(title: "zsh").help] + states.map { model($0).chipIndicator(title: "zsh").help }
        for help in helps {
            #expect(!help.isEmpty)
            #expect(help.contains("on gordon"), "\(help)")
        }
    }

    @Test func indicatorRotatesWhileConnectingAndReconnecting() {
        #expect(RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock()).chipIndicator(title: "zsh").rotates)
        #expect(model(.reconnecting(attempt: 1)).chipIndicator(title: "zsh").rotates)
        #expect(!model(.live(.controller)).chipIndicator(title: "zsh").rotates)
        #expect(!model(.unreachable).chipIndicator(title: "zsh").rotates)
        #expect(!model(.ended(exitCode: 0)).chipIndicator(title: "zsh").rotates)
    }

    @Test func titleDimmedForConnectingStoppedEnded() {
        #expect(model(.reconnecting(attempt: 1)).chipIndicator(title: "zsh").titleDimmed)
        #expect(model(.stopped(.gone)).chipIndicator(title: "zsh").titleDimmed)
        #expect(model(.unreachable).chipIndicator(title: "zsh").titleDimmed)
        #expect(model(.ended(exitCode: 0)).chipIndicator(title: "zsh").titleDimmed)
        #expect(!model(.live(.controller)).chipIndicator(title: "zsh").titleDimmed)
        #expect(!model(.live(.observer)).chipIndicator(title: "zsh").titleDimmed)
    }

    @Test func warningTintOnlyForCantConnect() {
        #expect(model(.unreachable).chipIndicator(title: "zsh").tint == .warning)
        #expect(model(.stopped(.notPaired)).chipIndicator(title: "zsh").tint == .warning)
        for state: RemoteConnectionState in [.live(.controller), .live(.observer), .reconnecting(attempt: 1), .ended(exitCode: 0)] {
            #expect(model(state).chipIndicator(title: "zsh").tint == .secondary)
        }
    }

    @Test func chipHelpNamesServerAndRole() {
        #expect(model(.live(.controller)).chipIndicator(title: "zsh").help == "zsh, on gordon, controller, connected")
        #expect(model(.reconnecting(attempt: 1)).chipIndicator(title: "zsh").help == "zsh, on gordon, reconnecting")
        #expect(model(.unreachable).chipIndicator(title: "zsh").help == "zsh, on gordon, can\u{2019}t connect")
        #expect(model(.ended(exitCode: 0)).chipIndicator(title: "zsh").help == "zsh, on gordon, ended")
    }

    @Test func chipHelpNamesControllerWhileObserving() {
        let control = RemoteControlInfo(controllerName: "MacBook Pro", heldByThisMac: false, creatorIsMine: nil, creatorOnlyByOther: false)
        #expect(model(.live(.observer), control: control).chipIndicator(title: "htop").help == "htop, on gordon, observing, MacBook Pro in control")
    }

    @Test func closeHelpOnlyWhileTerminalRuns() {
        let text = "Close Tab. The remote terminal keeps running on gordon."
        #expect(model(.live(.controller)).chipIndicator(title: "zsh").closeHelp == text)
        #expect(model(.reconnecting(attempt: 1)).chipIndicator(title: "zsh").closeHelp == text)
        #expect(model(.unreachable).chipIndicator(title: "zsh").closeHelp == text)
        #expect(model(.ended(exitCode: 0)).chipIndicator(title: "zsh").closeHelp == nil)
        #expect(model(.stopped(.gone)).chipIndicator(title: "zsh").closeHelp == nil)
    }

    /// Nobody has looked at it yet, so it is still "connecting" (#1303).
    @Test func aTabKnownToBeOverSaysEnded() {
        let known = model(.connecting)
        let turning = known.chipIndicator(title: "zsh")
        #expect(turning.rotates && turning.closeHelp != nil && known.keepsRunningOnServer)

        known.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .connecting, isKnownOver: true))
        let ended = known.chipIndicator(title: "zsh")
        #expect(ended == model(.ended(exitCode: 0)).chipIndicator(title: "zsh"))
        #expect(ended.systemImage == "stop.circle" && !ended.rotates && ended.closeHelp == nil)
        #expect(ended.help == "zsh, on gordon, ended")
        #expect(!known.keepsRunningOnServer)
        #expect(known.connection == .connecting)

        known.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .connecting))
        #expect(known.chipIndicator(title: "zsh") == turning)
        #expect(known.keepsRunningOnServer)
    }
}

@MainActor
struct CloseAllAlternateGuardTests {
    private func fileMenu() -> (NSMenu, close: NSMenuItem, closeAll: NSMenuItem, end: NSMenuItem) {
        let main = NSMenu()
        let file = NSMenu(title: "File")
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        fileItem.submenu = file
        main.addItem(fileItem)
        let close = NSMenuItem(title: "Close", action: nil, keyEquivalent: "w")
        close.keyEquivalentModifierMask = [.command]
        let closeAll = NSMenuItem(title: "Close All", action: nil, keyEquivalent: "w")
        closeAll.keyEquivalentModifierMask = [.command, .option]
        closeAll.isAlternate = true
        let end = NSMenuItem(title: "End Remote Terminal", action: nil, keyEquivalent: "w")
        end.keyEquivalentModifierMask = [.command, .option]
        file.addItem(close)
        file.addItem(closeAll)
        file.addItem(end)
        return (main, close, closeAll, end)
    }

    @Test func hidesOptionCommandWAlternateWhenGateOpen() {
        let (menu, _, closeAll, _) = fileMenu()
        CloseAllAlternateGuard.apply(to: menu, gateOpen: true)
        #expect(closeAll.isHidden)
    }

    @Test func restoresWhenGateClosed() {
        let (menu, _, closeAll, _) = fileMenu()
        CloseAllAlternateGuard.apply(to: menu, gateOpen: true)
        CloseAllAlternateGuard.apply(to: menu, gateOpen: false)
        #expect(!closeAll.isHidden)
    }

    @Test func leavesEndRemoteTerminalItemAlone() {
        let (menu, _, _, end) = fileMenu()
        CloseAllAlternateGuard.apply(to: menu, gateOpen: true)
        #expect(!end.isHidden)
    }

    @Test func ignoresNonAlternateItems() {
        let (menu, close, _, _) = fileMenu()
        let other = NSMenuItem(title: "Other", action: nil, keyEquivalent: "w")
        other.keyEquivalentModifierMask = [.command, .shift]
        other.isAlternate = true
        menu.items[0].submenu?.addItem(other)
        CloseAllAlternateGuard.apply(to: menu, gateOpen: true)
        #expect(!close.isHidden)
        #expect(!other.isHidden)
    }

    /// SwiftUI can put Close All back at any time. Opening a submenu must not
    /// change the menu under the user; the next opening of the menu bar does.
    @Test func openingASubmenuChangesNothingInTheMainMenu() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let (menu, _, closeAll, _) = fileMenu()
        let center = NotificationCenter()
        let tracking = MenuTracking(center: center, mainMenu: { menu }, whenIdle: { _ in })
        tracking.start()
        CloseAllAlternateGuard.install(store: f.store, tracking: tracking, mainMenu: { menu }, schedule: { _ in })
        #expect(closeAll.isHidden, "applied at install")
        closeAll.isHidden = false
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        #expect(closeAll.isHidden, "applied before the first menu shows")
        closeAll.isHidden = false
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu.items[0].submenu)
        #expect(!closeAll.isHidden)
    }

    @Test func appliesAfterTrackingEnds() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let (menu, _, closeAll, _) = fileMenu()
        let center = NotificationCenter()
        let turns = ManualTurns()
        let tracking = MenuTracking(center: center, mainMenu: { menu }, whenIdle: { _ in })
        tracking.start()
        CloseAllAlternateGuard.install(store: f.store, tracking: tracking, mainMenu: { menu }, schedule: { turns.schedule($0) })
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        closeAll.isHidden = false
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        #expect(!closeAll.isHidden, "not inside the notification")
        turns.runOne()
        #expect(closeAll.isHidden)
    }
}

/// End Remote Terminal on a listed terminal with no Tab here (#0851).
@MainActor
struct RemoteListedEndTests {
    private let server = RemoteFinishing.server
    private static let me = "cc33"
    private let access = RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: me, permissions: ["controlOwn"]))

    private static func mine(observers: Int = 0, controller: String? = nil, purpose: TerminalPurpose = .interactive,
                             state: TerminalState = .running, labels: [String: String] = [:]) -> TerminalInfo {
        TerminalInfo(id: "t9", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: controller,
                     observerCount: observers, state: state, creator: .device(name: "Batty", keyHash: me), labels: labels, purpose: purpose)
    }

    /// The store with a fake gateway that lists `listed` on gordon.
    private func fixture(listing listed: [TerminalInfo]) -> (RemoteCreateFixture, FakeTargetedGatewayCalls) {
        let f = RemoteCreateFixture()
        let calls = FakeTargetedGatewayCalls()
        f.store.remoteCalls = calls
        f.store.remoteTerminalRegistry = f.store.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: nil)
        list(listed, on: calls)
        return (f, calls)
    }

    private func list(_ listed: [TerminalInfo], on calls: FakeTargetedGatewayCalls) {
        calls.answer("terminals", pin: "aa11", with: .success(.terminals(listed)))
    }

    /// The End task's value under the hang guard; nil when the guard fired.
    private func finish(_ task: Task<Result<Void, GatewayCallError>?, Never>?,
                        sourceLocation: SourceLocation = #_sourceLocation) async -> Result<Void, GatewayCallError>?? {
        guard let task else { return .some(nil) }
        return await awaitTaskValueBounded(task, sourceLocation: sourceLocation)
    }

    private func terminates(_ calls: FakeTargetedGatewayCalls) -> Int {
        calls.calls.filter { $0 == .terminate(GatewayServerTarget(pin: "aa11"), id: "t9") }.count
    }

    @Test func endWithoutTabAndNoOthersTerminatesWithoutAsking() async throws {
        let (f, calls) = fixture(listing: [Self.mine()])
        defer { f.tearDown() }
        let task = try #require(f.store.requestEndRemoteTerminal(terminal: Self.mine(), on: server, access: access, in: f.window))
        let result = try #require(await finish(task))
        if case .success? = result {} else { Issue.record("expected the terminate to succeed") }
        #expect(f.window.pendingRemoteEnd == nil)
        #expect(terminates(calls) == 1)
        await awaitTaskBounded(f.store.remoteTerminalRegistry.eventTask)
        #expect(calls.calls.filter { $0.kind == "terminals" }.count == 2, "one lookup, then End refreshes its server")
    }

    @Test func endWithoutTabAndObserversAsks() async throws {
        let (f, calls) = fixture(listing: [Self.mine(observers: 2)])
        defer { f.tearDown() }
        let task = try #require(f.store.requestEndRemoteTerminal(terminal: Self.mine(observers: 2), on: server, access: access, in: f.window))
        #expect(try #require(await finish(task)) == nil)
        #expect(f.window.pendingRemoteEnd?.target == .terminal(pin: "aa11", terminalID: "t9"))
        #expect(f.window.pendingRemoteEnd?.others == 2)
        #expect(f.window.pendingRemoteEnd?.tabID == nil)
        #expect(terminates(calls) == 0)
    }

    @Test func endConfirmationNamesTheTerminalWithoutControls() async throws {
        let listed = Self.mine(observers: 2, labels: [RemoteAgentLabels.nameKey: "a\u{202E}bc"])
        let (f, _) = fixture(listing: [listed])
        defer { f.tearDown() }
        let task = try #require(f.store.requestEndRemoteTerminal(terminal: listed, on: server, access: access, in: f.window))
        #expect(try #require(await finish(task)) == nil)
        #expect(f.window.pendingRemoteEnd?.terminalTitle == "abc")
    }

    /// Its description and an agent terminal's label can name anything else (#1311).
    @Test func endConfirmationNamesAnAgentAsItsRowDoes() async throws {
        var listed = Self.mine(purpose: .agent, labels: [RemoteNamedAgent.label: "AWS", RemoteAgentLabels.nameKey: "Homelab"])
        listed.parent = "t0"
        listed.description = "Website"
        let (f, _) = fixture(listing: [listed])
        defer { f.tearDown() }
        let task = try #require(f.store.requestEndRemoteTerminal(terminal: listed, on: server, access: access, in: f.window))
        #expect(try #require(await finish(task)) == nil)
        #expect(f.window.pendingRemoteEnd?.terminalTitle == "AWS")
    }

    @Test func endWithoutTabAgentInControlAsks() async throws {
        let (f, calls) = fixture(listing: [Self.mine(purpose: .agent)])
        defer { f.tearDown() }
        let agent = try #require(f.store.requestEndRemoteTerminal(terminal: Self.mine(purpose: .agent), on: server, access: access, in: f.window))
        #expect(try #require(await finish(agent)) == nil)
        #expect(f.window.pendingRemoteEnd != nil)
        f.window.cancelPendingRemoteEnd()
        list([Self.mine(controller: "Joe's Mac")], on: calls)
        let controlled = try #require(f.store.requestEndRemoteTerminal(terminal: Self.mine(controller: "Joe's Mac"), on: server, access: access, in: f.window))
        #expect(try #require(await finish(controlled)) == nil)
        #expect(f.window.pendingRemoteEnd?.others == 1)
        #expect(terminates(calls) == 0)
    }

    @Test func endWithoutTabUsesLiveObserverCount() async throws {
        let (f, calls) = fixture(listing: [Self.mine(observers: 1)])
        defer { f.tearDown() }
        let task = try #require(f.store.requestEndRemoteTerminal(terminal: Self.mine(), on: server, access: access, in: f.window))
        #expect(try #require(await finish(task)) == nil)
        #expect(f.window.pendingRemoteEnd?.others == 1, "the row said nobody; the lookup says one observer")
        #expect(terminates(calls) == 0)
    }

    @Test func endWithoutTabLookupFailureAsks() async throws {
        let (f, calls) = fixture(listing: [])
        defer { f.tearDown() }
        calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        let task = try #require(f.store.requestEndRemoteTerminal(terminal: Self.mine(), on: server, access: access, in: f.window))
        #expect(try #require(await finish(task)) == nil)
        let pending = try #require(f.window.pendingRemoteEnd)
        #expect(pending.others == nil)
        #expect(terminates(calls) == 0)
    }

    @Test func endWithoutTabTerminalGoneDropsTheRequest() async throws {
        let (f, calls) = fixture(listing: [Self.mine(state: .exited(code: 0))])
        defer { f.tearDown() }
        let task = try #require(f.store.requestEndRemoteTerminal(terminal: Self.mine(), on: server, access: access, in: f.window))
        #expect(try #require(await finish(task)) == nil)
        #expect(f.window.pendingRemoteEnd == nil)
        #expect(terminates(calls) == 0)
    }

    @Test func confirmEndWithoutTabTerminates() async throws {
        let (f, calls) = fixture(listing: [Self.mine(observers: 1)])
        defer { f.tearDown() }
        _ = await finish(f.store.requestEndRemoteTerminal(terminal: Self.mine(observers: 1), on: server, access: access, in: f.window))
        #expect(f.window.pendingRemoteEnd != nil)
        f.window.confirmPendingRemoteEnd()
        let running = try #require(f.store.remoteListEndsInFlight["aa11/t9"])
        _ = await finish(running.task)
        #expect(terminates(calls) == 1)
    }

    @Test func confirmAfterTerminalEndedDoesNothing() async throws {
        let (f, calls) = fixture(listing: [Self.mine(observers: 1)])
        defer { f.tearDown() }
        _ = await finish(f.store.requestEndRemoteTerminal(terminal: Self.mine(observers: 1), on: server, access: access, in: f.window))
        #expect(f.window.pendingRemoteEnd != nil)
        list([Self.mine(observers: 1, state: .exited(code: 0))], on: calls)
        f.window.confirmPendingRemoteEnd()
        let running = try #require(f.store.remoteListEndsInFlight["aa11/t9"])
        #expect(try #require(await finish(running.task)) == nil)
        #expect(terminates(calls) == 0)
        #expect(f.store.remoteTerminalRegistry.endErrors.isEmpty, "it ended on its own: the user got what they asked for")
    }

    @Test func confirmLookupFailureReportsVisibly() async throws {
        let (f, calls) = fixture(listing: [Self.mine(observers: 1)])
        defer { f.tearDown() }
        _ = await finish(f.store.requestEndRemoteTerminal(terminal: Self.mine(observers: 1), on: server, access: access, in: f.window))
        #expect(f.window.pendingRemoteEnd != nil)
        calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        f.window.confirmPendingRemoteEnd()
        let running = try #require(f.store.remoteListEndsInFlight["aa11/t9"])
        let result = try #require(await finish(running.task))
        if case .failure? = result {} else { Issue.record("expected the confirm to report a failure") }
        #expect(terminates(calls) == 0)
        #expect(f.store.remoteTerminalRegistry.endErrors["aa11"]
            == RemoteTerminalError(.noAddress(pin: "aa11"), operation: .terminate, serverName: "gordon").message)
    }

    @Test func confirmTerminateFailureReportsVisibly() async throws {
        let (f, calls) = fixture(listing: [Self.mine(observers: 1)])
        defer { f.tearDown() }
        _ = await finish(f.store.requestEndRemoteTerminal(terminal: Self.mine(observers: 1), on: server, access: access, in: f.window))
        #expect(f.window.pendingRemoteEnd != nil)
        calls.answer("terminate", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        f.window.confirmPendingRemoteEnd()
        let running = try #require(f.store.remoteListEndsInFlight["aa11/t9"])
        let result = try #require(await finish(running.task))
        if case .failure? = result {} else { Issue.record("expected the terminate to fail") }
        #expect(terminates(calls) == 1)
        let message = RemoteTerminalError(.noAddress(pin: "aa11"), operation: .terminate, serverName: "gordon").message
        #expect(f.store.remoteTerminalRegistry.endErrors["aa11"] == message)
        await awaitTaskBounded(f.store.remoteTerminalRegistry.eventTask)
        #expect(f.store.remoteTerminalRegistry.endErrors["aa11"] == message, "End's own follow-up refresh began before the failure")
        await f.store.remoteTerminalRegistry.refresh(pins: ["aa11"])
        #expect(f.store.remoteTerminalRegistry.endErrors["aa11"] == nil, "a later refresh clears it")
    }

    @Test func confirmAfterAccessLostDoesNothing() async throws {
        let (f, calls) = fixture(listing: [Self.mine(observers: 1)])
        defer { f.tearDown() }
        _ = await finish(f.store.requestEndRemoteTerminal(terminal: Self.mine(observers: 1), on: server, access: access, in: f.window))
        calls.answer("device", pin: "aa11", with: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Self.me, permissions: []))))
        f.window.confirmPendingRemoteEnd()
        let running = try #require(f.store.remoteListEndsInFlight["aa11/t9"])
        #expect(try #require(await finish(running.task)) == nil)
        #expect(terminates(calls) == 0)
    }

    @Test func doublePressDuringLookupStartsOneEnd() async throws {
        let (f, calls) = fixture(listing: [Self.mine()])
        defer { f.tearDown() }
        let first = try #require(f.store.requestEndRemoteTerminal(terminal: Self.mine(), on: server, access: access, in: f.window))
        let second = try #require(f.store.requestEndRemoteTerminal(terminal: Self.mine(), on: server, access: access, in: f.window))
        let lookupsBeforeEither = calls.calls.filter { $0.kind == "terminals" }.count
        #expect(lookupsBeforeEither == 0, "the lookup hasn't run when the second press lands")
        _ = await finish(first)
        _ = await finish(second)
        #expect(terminates(calls) == 1)
        #expect(f.store.remoteListEndsInFlight["aa11/t9"] == nil)
        #expect(f.window.pendingRemoteEnd == nil)
    }

    @Test func pendingListedEndClearsWhenTerminalDisappears() async throws {
        let (f, calls) = fixture(listing: [Self.mine(observers: 1)])
        defer { f.tearDown() }
        _ = await finish(f.store.requestEndRemoteTerminal(terminal: Self.mine(observers: 1), on: server, access: access, in: f.window))
        #expect(f.window.pendingRemoteEnd != nil)
        await f.store.remoteTerminalRegistry.refresh(pins: ["aa11"])
        #expect(f.window.pendingRemoteEnd != nil, "still listed and running: the sheet stays")
        list([], on: calls)
        await f.store.remoteTerminalRegistry.refresh(pins: ["aa11"])
        #expect(f.window.pendingRemoteEnd == nil)
    }

    @Test func pendingListedEndClearsWhenServerUnpairedOrGateCloses() async throws {
        let (f, _) = fixture(listing: [Self.mine(observers: 1)])
        defer { f.tearDown() }
        f.store.startRemoteTerminalRegistry()
        _ = await finish(f.store.requestEndRemoteTerminal(terminal: Self.mine(observers: 1), on: server, access: access, in: f.window))
        #expect(f.window.pendingRemoteEnd != nil)
        f.store.remoteServerDirectory.replace(with: [RemoteCreateFixture.joe])
        #expect(f.window.pendingRemoteEnd == nil, "gordon unpaired")

        f.store.remoteServerDirectory.replace(with: [RemoteCreateFixture.gordon])
        _ = await finish(f.store.requestEndRemoteTerminal(terminal: Self.mine(observers: 1), on: server, access: access, in: f.window))
        #expect(f.window.pendingRemoteEnd != nil)
        nonisolated final class Count: @unchecked Sendable { var value = 0 }
        let heard = Count()
        let token = NotificationCenter.default.addObserver(forName: .battyRemoteTerminalsGateClosed, object: nil, queue: nil) { _ in heard.value += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        f.store.remoteServerDirectory.clear()
        #expect(f.window.pendingRemoteEnd == nil, "the gate closed")
        #expect(heard.value == 1, "the toolbar's popover hears the gate close")
    }

    @Test func endWithoutPermissionDoesNothing() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let observeOnly = RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: Self.me, permissions: []))
        #expect(f.store.requestEndRemoteTerminal(terminal: Self.mine(), on: server, access: observeOnly, in: f.window) == nil)
        #expect(f.store.requestEndRemoteTerminal(terminal: Self.mine(), on: server, access: nil, in: f.window) == nil)
    }
}
