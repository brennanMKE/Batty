// RemoteSignInPreflightTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Creates, Take Control and the Sign In… remedy on a server bound to an account: the UI signs
/// in first when the sign-in is too old, and nothing else ever shows the sign-in sheet.
@MainActor
struct RemoteSignInPreflightTests {
    static let details = GatewayServerDetails(serverVersion: "1.0", platform: nil, capabilities: nil, learnedAt: .distantPast, account: FakeOIDCServer.account)
    static let boundGordon = GatewayPairedServer(pin: "aa11", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [],
                                                 lastWorkingAddress: nil, shortName: "gordon", details: details)
    static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")

    /// A fixture whose store signs in through `kit`, already signed in 15 minutes ago (older than
    /// the server's 10-minute window).
    private func fixture(bound: Bool = true) async -> (RemoteCreateFixture, SignInKit) {
        let f = RemoteCreateFixture(servers: [bound ? Self.boundGordon : RemoteCreateFixture.gordon])
        let kit = SignInKit()
        f.store.accountSignIn = kit.store
        kit.server.authTime = SignInKit.start.addingTimeInterval(-900)
        await kit.store.signIn(account: FakeOIDCServer.account, serverName: "gordon", recent: false)
        kit.server.authTime = SignInKit.start
        return (f, kit)
    }

    @Test func uiCreateOnBoundServerWithOldSignInSignsInFirst() async throws {
        let (f, kit) = await fixture()
        defer { f.tearDown() }
        #expect(f.store.createRemoteTerminal(on: Self.gordon, in: f.window) == .signingIn)
        #expect(f.requests.isEmpty)
        let task = try #require(f.store.remoteSignInTask)
        #expect(await task.value)
        #expect(kit.presenter.urls.count == 2)
        #expect(kit.presenter.query("max_age", at: 1) == "300")
        #expect(f.requests.count == 1)
        #expect(f.firstPane.tabs.count == 2)
        // Now recent: the next create goes straight through.
        #expect(f.tab(f.store.createRemoteTerminal(on: Self.gordon, in: f.window)) != nil)
        #expect(kit.presenter.urls.count == 2)
    }

    @Test func uiCreateOnUnboundServerNeverSignsIn() async throws {
        let (f, kit) = await fixture(bound: false)
        defer { f.tearDown() }
        #expect(f.tab(f.store.createRemoteTerminal(on: Self.gordon, in: f.window)) != nil)
        #expect(f.store.remoteSignInTask == nil)
        #expect(kit.presenter.urls.count == 1)
        #expect(await f.store.ensureRecentSignIn(server: Self.gordon))
        #expect(kit.presenter.urls.count == 1)
    }

    @Test func cancelledSignInDoesNotCreate() async throws {
        let (f, kit) = await fixture()
        defer { f.tearDown() }
        kit.presenter.cancels = true
        #expect(f.store.createRemoteTerminal(on: Self.gordon, in: f.window) == .signingIn)
        let task = try #require(f.store.remoteSignInTask)
        #expect(await task.value == false)
        #expect(f.requests.isEmpty)
        #expect(f.firstPane.tabs.count == 1)
    }

    @Test func cliCreateNeverPresents() async throws {
        let (f, kit) = await fixture()
        defer { f.tearDown() }
        let spec = RemoteTabSpec(server: Self.gordon, request: .create(workingDirectory: "~", command: nil, labels: [:]),
                                 channel: FakeRemoteChannel(), clock: TestClock())
        #expect(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id) != nil)
        #expect(f.store.remoteSignInTask == nil)
        #expect(kit.presenter.urls.count == 1)
        // A gateway ask for a recent sign-in is answered without the sheet.
        #expect(await kit.store.answer(kit.request(.recentSignIn(maxAge: nil))) == .signInRequired(recent: true))
        #expect(kit.presenter.urls.count == 1)
    }

    /// A controller Tab on gordon whose stream the gateway ended with `reason`, so the bridge
    /// has stopped, and the Tab shows it.
    private func stoppedTab(_ f: RemoteCreateFixture, channel: FakeRemoteChannel, role: TerminalRole = .controller, server: RemoteServerRef = gordon, reason: GatewayStreamEnded.Reason) async throws -> TabRuntime {
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: role), channel: channel, clock: TestClock())
        let tab = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        let bridge = try #require(tab.remoteBridge)
        bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        let open = try #require(await channel.opens.next())
        open.events(.ended(reason, terminal: nil))
        tab.remote?.apply(bridge.snapshot)
        guard case .stopped = tab.remote?.connection else {
            Issue.record("the Tab didn't stop: \(String(describing: tab.remote?.connection))")
            throw CancellationError()
        }
        return tab
    }

    @Test func signInRemedySignsInThenRetries() async throws {
        let (f, kit) = await fixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let needed = GatewaySignInNeeded(account: FakeOIDCServer.account, serverName: "gordon", recent: true, appUnavailable: false)
        let tab = try await stoppedTab(f, channel: channel, reason: .failed(.signInRequired(needed)))
        #expect(f.store.remoteTabOffers(for: tab).remedy == .signIn)
        var opened = 0
        let performed = f.store.performRemoteRemedy(tabID: tab.id, openSettings: { opened += 1 })
        #expect(performed)
        #expect(opened == 0)
        let task = try #require(f.store.remoteSignInTask)
        #expect(await task.value)
        #expect(kit.presenter.urls.count == 2)
        #expect(kit.presenter.query("max_age", at: 1) == "300")
        #expect(kit.store.hasRecentSignIn(FakeOIDCServer.account))
        let reopened = try #require(await channel.opens.next(), "the remedy didn't open the stream again")
        #expect(reopened.terminalID == "t1")
        #expect(reopened.role == .controller)
        #expect(channel.opens.buffered.isEmpty, "it is tried again once")
    }

    @Test func cancelledRemedyDoesNotRetry() async throws {
        let (f, kit) = await fixture()
        defer { f.tearDown() }
        kit.presenter.cancels = true
        let channel = FakeRemoteChannel()
        let refused = GatewayCallError.belfry(.unauthorized(GatewayAuthChallenge(error: nil, description: nil, maxAge: nil)))
        let tab = try await stoppedTab(f, channel: channel, reason: .failed(refused))
        #expect(f.store.remoteTabOffers(for: tab).remedy == .signIn)
        let performed = f.store.performRemoteRemedy(tabID: tab.id, openSettings: {})
        #expect(performed)
        let task = try #require(f.store.remoteSignInTask)
        #expect(await task.value == false)
        #expect(kit.presenter.query("max_age", at: 1) == "300", "the Tab goes on to take control")
        // Try Again moves a stopped bridge to reconnecting before it reopens, so a bridge still
        // stopped once the task has returned was never asked to reopen.
        guard case .stopped? = tab.remoteBridge?.snapshot.connection else {
            Issue.record("the cancelled remedy retried: \(String(describing: tab.remoteBridge?.snapshot.connection))")
            return
        }
        #expect(channel.opens.buffered.isEmpty)
    }

    // MARK: - Creates and lookups that were refused (#1233)

    private static func needed(recent: Bool, account: AccountRequirements = FakeOIDCServer.account) -> GatewayCallError {
        .signInRequired(GatewaySignInNeeded(account: account, serverName: "gordon", recent: recent, appUnavailable: false))
    }

    /// Waits for what the Tab does now, then shows its state.
    private func settle(_ tab: TabRuntime) async throws {
        let bridge = try #require(tab.remoteBridge)
        if let attach = bridge.pendingAttach { try #require(await awaitBounded { await attach.value }) }
        tab.remote?.apply(bridge.snapshot)
    }

    /// A Project's Tab on `server`, stopped at its first call.
    private func stoppedSlotTab(_ f: RemoteCreateFixture, _ server: ScriptedCreateServer, pane: Int = 0) async throws -> TabRuntime {
        let spec = RemoteTabSpec(server: Self.gordon, request: RemoteCreateWaitHarness.slot(pane), channel: server, clock: TestClock())
        let tab = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        tab.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
        try await settle(tab)
        guard case .stopped = tab.remote?.connection else {
            Issue.record("the Tab didn't stop: \(String(describing: tab.remote?.connection))")
            throw CancellationError()
        }
        #expect(f.store.remoteTabOffers(for: tab).remedy == .signIn)
        return tab
    }

    /// Sign In… on the Tab; whether the user signed in, nil when it isn't offered.
    private func chooseSignIn(_ tabID: UUID, in store: AppStateStore) async -> Bool? {
        guard store.performRemoteRemedy(tabID: tabID, openSettings: {}) else { return nil }
        return await store.remoteSignInTask?.value
    }

    private final class Sink: TerminalInputSink {
        let events = AsyncMailbox<String>()

        func paste(text: String) -> Bool {
            events.put(text)
            return true
        }

        func pressReturn() -> Bool {
            events.put("return")
            return true
        }
    }

    @Test func signingInCreatesTheTerminalAndTypesTheStartupCommandOnce() async throws {
        let f = try RemoteProjectFixture(startupCommand: "make", panes: [.terminal(tabs: [ProjectTab(workingDirectory: ".", startupCommand: "make")])],
                                         servers: [Self.boundGordon])
        defer { f.tearDown() }
        let kit = SignInKit()
        f.store.accountSignIn = kit.store
        let sink = Sink()
        f.store.startupInputSinkFactory = { _ in sink }
        f.store.startupReadinessClock = TestClock()
        let server = ScriptedCreateServer([.refuse(RemoteCreateWaitTests.recentSignIn)])
        f.store.remoteTabSpecFactory = { RemoteTabSpec(server: $0, request: $1, channel: server, clock: TestClock()) }
        let session = try f.open()
        f.store.armStartupCommands(of: f.project, in: session)
        let tab = try #require(session.tree.allPanes.first?.tabs.first)
        defer { tab.remoteBridge?.close() }
        tab.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
        try await settle(tab)
        try #require(tab.remote?.connection == .stopped(.createFailed(RemoteCreateWaitTests.recentSignIn)))
        #expect(kit.presenter.urls.isEmpty)
        #expect(await chooseSignIn(tab.id, in: f.store) == true)
        #expect(kit.presenter.urls.count == 1)
        #expect(kit.presenter.query("max_age") == "300")
        try await settle(tab)
        #expect(tab.remote?.terminalID == "new1")
        #expect(sink.events.buffered.isEmpty)
        let open = try #require(await server.inner.opens.next())
        #expect(server.inner.opens.buffered.isEmpty, "it is tried again once")
        open.events(.frame(.replayEnd))
        open.events(.frame(.metadata(TerminalMetadata(workingDirectory: "/srv/repo"))))
        try await settle(tab)
        #expect(await sink.events.next() == "make")
        #expect(await sink.events.next() == "return")
        #expect(server.createCount == 2)
        // Another sign-in on the running Tab types nothing.
        f.store.retryRemoteTab(tabID: tab.id)
        try await settle(tab)
        #expect(sink.events.buffered.isEmpty)
    }

    @Test func signingInOnOneTabGoesOnWithAllOfThatAccount() async throws {
        let (f, kit) = await fixture()
        defer { f.tearDown() }
        let server = ScriptedCreateServer(Array(repeating: .refuse(Self.needed(recent: true)), count: 3))
        var tabs: [TabRuntime] = []
        for pane in 0..<3 { tabs.append(try await stoppedSlotTab(f, server, pane: pane)) }
        defer { tabs.forEach { $0.remoteBridge?.close() } }
        #expect(await chooseSignIn(tabs[1].id, in: f.store) == true)
        #expect(kit.presenter.urls.count == 2)
        for tab in tabs {
            try await settle(tab)
            #expect(tab.remote?.terminalID != nil)
        }
        #expect(server.createCount == 6)
        #expect(Set(tabs.compactMap { $0.remote?.terminalID }).count == 3)
    }

    /// The Tab still offers Sign In… when the others are chosen.
    @Test func theTabThatSignedInIsNotRetriedTwice() async throws {
        let (f, _) = await fixture()
        defer { f.tearDown() }
        let server = ScriptedCreateServer(Array(repeating: .refuse(Self.needed(recent: true)), count: 3))
        var tabs: [TabRuntime] = []
        for pane in 0..<3 { tabs.append(try await stoppedSlotTab(f, server, pane: pane)) }
        defer { tabs.forEach { $0.remoteBridge?.close() } }
        let others = f.store.remoteTabs(waitingFor: FakeOIDCServer.account, on: Self.gordon.pin, besides: tabs[1].id)
        #expect(Set(others) == [tabs[0].id, tabs[2].id] && others.count == 2)
    }

    @Test func tabsOfAnotherAccountStayAsTheyAre() async throws {
        let (f, _) = await fixture()
        defer { f.tearDown() }
        let other = AccountRequirements(issuer: "https://other.example.test", audience: "belfry", recentSignInSeconds: 600)
        let elsewhere = try await stoppedTab(f, channel: FakeRemoteChannel(), server: RemoteServerRef(pin: "bb22", name: "joe"),
                                             reason: .failed(Self.needed(recent: true, account: other)))
        let tab = try await stoppedSlotTab(f, ScriptedCreateServer([.refuse(Self.needed(recent: true))]))
        defer { tab.remoteBridge?.close() }
        #expect(await chooseSignIn(tab.id, in: f.store) == true)
        try await settle(tab)
        #expect(tab.remote?.terminalID != nil)
        #expect(elsewhere.remoteBridge?.snapshot.connection == .stopped(.unavailable(Self.needed(recent: true, account: other))))
    }

    /// The lookup needs only a valid one, but the create after it a recent one.
    @Test func aLookupWithoutASignInAsksForARecentOne() async throws {
        let (f, kit) = await fixture()
        defer { f.tearDown() }
        let server = ScriptedCreateServer()
        server.failLookups(Self.needed(recent: false))
        let tab = try await stoppedSlotTab(f, server)
        defer { tab.remoteBridge?.close() }
        server.failLookups(nil)
        #expect(await chooseSignIn(tab.id, in: f.store) == true)
        #expect(kit.presenter.query("max_age", at: 1) == "300")
        try await settle(tab)
        #expect(tab.remote?.slotResolution == .created)
        #expect(server.createCount == 1)
    }

    @Test func anObserverAsksForAnySignIn() async throws {
        let (f, kit) = await fixture()
        defer { f.tearDown() }
        let tab = try await stoppedTab(f, channel: FakeRemoteChannel(), role: .observer, reason: .failed(Self.needed(recent: false)))
        #expect(await chooseSignIn(tab.id, in: f.store) == true)
        #expect(kit.presenter.urls.count == 2)
        #expect(kit.presenter.query("max_age", at: 1) == nil)
    }

    @Test func aCancelledSignInLeavesTheTabAsItWas() async throws {
        let (f, kit) = await fixture()
        defer { f.tearDown() }
        kit.presenter.cancels = true
        let error = Self.needed(recent: true)
        let server = ScriptedCreateServer([.refuse(error)])
        let tab = try await stoppedSlotTab(f, server)
        #expect(await chooseSignIn(tab.id, in: f.store) == false)
        #expect(tab.remoteBridge?.snapshot.connection == .stopped(.createFailed(error)))
        #expect(f.store.remoteTabOffers(for: tab).remedy == .signIn)
        #expect(server.createCount == 1)
    }

    // MARK: - A restored Tab whose server had no saved name

    /// An observer Tab made before its server's name was known, and named since.
    private func renamedTab(_ f: RemoteCreateFixture, channel: FakeRemoteChannel, exits: Bool = false) async throws -> TabRuntime {
        let spec = RemoteTabSpec(server: RemoteServerRef(pin: Self.gordon.pin, savedName: nil), request: .attach(terminalID: "t1", role: .observer),
                                 channel: channel, clock: TestClock())
        let tab = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        let bridge = try #require(tab.remoteBridge)
        bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        let open = try #require(await channel.opens.next())
        open.events(.frame(.replayEnd))
        if exits { open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9))) }
        await bridge.pendingControlLookup?.value
        tab.remote?.apply(bridge.snapshot)
        #expect(tab.remote?.server.name == "server")
        f.store.refreshRemoteTabServerNames([Self.gordon])
        return tab
    }

    @Test func takeControlOnARestoredTabNamesTheServer() async throws {
        let (f, kit) = await fixture()
        defer { f.tearDown() }
        let tab = try await renamedTab(f, channel: FakeRemoteChannel())
        #expect(f.store.performRemoteControl(.takeControl, tabID: tab.id))
        #expect(await f.store.remoteSignInTask?.value == true)
        #expect(kit.presenter.urls.count == 2)
        #expect(kit.store.lastServerNameForTesting == "gordon")
    }

    @Test func takeOverOnARestoredTabNamesTheServer() async throws {
        let (f, kit) = await fixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(AgentTerminalFixture.info(creatorOnly: true, observers: 1)))
        let tab = try await renamedTab(f, channel: channel)
        #expect(f.store.performRemoteControl(.takeControl, tabID: tab.id))
        f.store.confirmTakeOver(try #require(f.window.pendingTakeOver))
        #expect(await f.store.remoteSignInTask?.value == true)
        #expect(kit.presenter.urls.count == 2)
        #expect(kit.store.lastServerNameForTesting == "gordon")
    }

    @Test func forgetOnARestoredTabNamesTheServer() async throws {
        let (f, kit) = await fixture()
        defer { f.tearDown() }
        kit.presenter.cancels = true
        let tab = try await renamedTab(f, channel: FakeRemoteChannel(), exits: true)
        guard case .failure = await f.store.forgetRemoteTab(tabID: tab.id) else {
            Issue.record("the cancelled sign-in went on to forget")
            return
        }
        #expect(kit.presenter.urls.count == 2)
        #expect(kit.store.lastServerNameForTesting == "gordon")
    }
}
