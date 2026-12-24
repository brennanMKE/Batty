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
    private func stoppedTab(_ f: RemoteCreateFixture, channel: FakeRemoteChannel, reason: GatewayStreamEnded.Reason) async throws -> TabRuntime {
        let spec = RemoteTabSpec(server: Self.gordon, request: .attach(terminalID: "t1", role: .controller), channel: channel, clock: TestClock())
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
        #expect(kit.presenter.query("max_age", at: 1) == nil)
        // Try Again moves a stopped bridge to reconnecting before it reopens, so a bridge still
        // stopped once the task has returned was never asked to reopen.
        guard case .stopped? = tab.remoteBridge?.snapshot.connection else {
            Issue.record("the cancelled remedy retried: \(String(describing: tab.remoteBridge?.snapshot.connection))")
            return
        }
        #expect(channel.opens.buffered.isEmpty)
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
