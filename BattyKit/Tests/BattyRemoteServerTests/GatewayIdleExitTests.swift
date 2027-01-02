// GatewayIdleExitTests.swift

@testable import BattyGatewayTestSupport
@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyGatewayCore
@testable import BattyKitTestSupport
import BelfryClient
import BelfryProtocol
import Darwin
import Foundation
import GatewayProtocol
import Testing

/// How long the helper stays without a client, and what it holds then (#1327).
nonisolated struct GatewayIdleExitTests {
    /// A service on a clock the test moves; `idle` hears each `onIdle`.
    private struct Helper {
        let clock = TestClock()
        let idle = AsyncMailbox<Bool>()
        let service: GatewayService

        init() {
            service = GatewayService(pid: 77, keyStatus: { GatewayChannelFixtures.readyKey }, idleClock: clock, onIdle: { [idle] in idle.put(true) })
        }

        /// A client that got its `helloAck` from this service.
        func client() async throws -> RawGatewayPeer {
            let (serviceFD, peerFD) = GatewaySocketPair.make()
            service.addClient(fd: serviceFD)
            let peer = RawGatewayPeer(fd: peerFD)
            peer.send(.hello(GatewayHello(protocolVersion: GatewayProtocolVersion.current, clientKind: "test")))
            let message = await peer.messages.next()
            guard case .helloAck(let ack)? = message else {
                throw ReconnectHarness.Failure(description: "expected helloAck, got \(String(describing: message))")
            }
            #expect(ack.pid == 77)
            return peer
        }

        /// Closes the last client and returns once the grace time runs.
        func leave(_ peer: RawGatewayPeer) async throws {
            peer.close()
            try #require(await clock.waitForSleepers(1))
        }

        /// `onIdle` wasn't called by anything already done.
        var stays: Bool {
            service.queue.sync {}
            return idle.buffered.isEmpty
        }
    }

    @Test func theLastClientClosingStartsTheGrace() async throws {
        let helper = Helper()
        let peer = try await helper.client()
        #expect(helper.clock.pendingCount == 0)
        try await helper.leave(peer)
        #expect(helper.stays)
        #expect(helper.clock.pendingCount == 1)
        #expect(await helper.clock.advance(by: GatewayService.idleGrace) == 1)
        #expect(await helper.idle.next() == true)
    }

    @Test func aClientWithinTheGraceKeepsTheHelper() async throws {
        let helper = Helper()
        try await helper.leave(try await helper.client())
        let next = try await helper.client()
        #expect(helper.clock.pendingCount == 0)
        await helper.clock.advance(by: GatewayService.idleGrace)
        #expect(helper.stays)
        next.close()
    }

    /// The wait ended, but a client was added before the queue heard of it.
    @Test func aWaitThatEndedAsAClientCameIsIgnored() async throws {
        let helper = Helper()
        let service = helper.service
        try await helper.leave(try await helper.client())
        let ended = service.queue.sync { service.idleToken }
        let next = try await helper.client()
        service.queue.sync { service.idleTimerEnded(ended) }
        #expect(helper.stays)
        // Nor does it cut the next wait short.
        try await helper.leave(next)
        service.queue.sync { service.idleTimerEnded(ended) }
        #expect(helper.stays)
        #expect(await helper.clock.advance(by: GatewayService.idleGrace) == 1)
        #expect(await helper.idle.next() == true)
    }

    @Test func theGraceStartsAgainAfterEachLastClient() async throws {
        let helper = Helper()
        let almost = GatewayService.idleGrace - .seconds(1)
        try await helper.leave(try await helper.client())
        #expect(await helper.clock.advance(by: almost) == 0)
        try await helper.leave(try await helper.client())
        #expect(await helper.clock.advance(by: almost) == 0)
        #expect(helper.stays)
        #expect(await helper.clock.advance(by: .seconds(1)) == 1)
        #expect(await helper.idle.next() == true)
    }

    @Test func aDeadRequestDoesNotEndTheHelperUnderTheNextOne() async throws {
        let helper = Helper()
        let (serviceFD, abandonedFD) = GatewaySocketPair.make()
        Darwin.close(abandonedFD)
        helper.service.addClient(fd: serviceFD)
        try #require(await helper.clock.waitForSleepers(1))
        #expect(helper.stays)
        let live = try await helper.client()
        await helper.clock.advance(by: GatewayService.idleGrace)
        #expect(helper.stays)
        live.close()
    }

    @Test func aHelperNobodyConnectsToGoesAway() async throws {
        let helper = Helper()
        helper.service.startIdleTimer()
        try #require(await helper.clock.waitForSleepers(1))
        #expect(await helper.clock.advance(by: GatewayService.idleGrace) == 1)
        #expect(await helper.idle.next() == true)
    }

    @Test func oneOfTwoClientsClosingStartsNothing() async throws {
        let helper = Helper()
        let staying = try await helper.client()
        let (serviceFD, peerFD) = GatewaySocketPair.make()
        helper.service.addClient(fd: serviceFD)
        let leaving = RawGatewayPeer(fd: peerFD)
        // Refused for want of a hello: its end closes once the service has let go of it.
        leaving.send(.status(GatewayChannelFixtures.readyKey))
        #expect(await leaving.closed.next() == true)
        #expect(helper.stays)
        // On the queue, since a timer made there registers its sleep only later.
        #expect(helper.service.queue.sync { !helper.service.isWaitingToExit })
        #expect(helper.clock.pendingCount == 0)
        staying.close()
    }

    @Test func anIdleHelperHoldsNoServerConnection() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let events = AsyncMailbox<GatewayDataEvent>()
        let handle = harness.client.openData(target: RelayHarness.target, open: CounterDataService.open(source: "a")) { events.put($0) }
        let link = try #require(await harness.fake.dataLinks.next())
        #expect(await events.next() == .opened(DataOpened(service: "counter", version: 1), epoch: link.epoch))
        harness.client.stop()
        try #require(await harness.idleClock.waitForSleepers(1))
        #expect(link.isClosed)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(harness.livenessClock.pendingCount == 0)
        #expect(harness.idle.buffered.isEmpty)
        withExtendedLifetime(handle) {}
    }

    @Test func anIdleHelperBrowsesNothingAndForgetsTokens() async throws {
        let browser = FakeBonjourBrowser()
        let harness = try RelayHarness(browse: browser.browse)
        let service = harness.service
        try await harness.connect()
        #expect(try await harness.call(.discoveryStart).get() == .done)
        let account = GatewayTokenBrokerFixtures.account
        service.tokenBroker.setAsk { _, _, _ in
            .token(GatewayBearerToken(value: "tok", expiresAt: RelayHarness.now.addingTimeInterval(3600), authTime: nil))
        }
        _ = try await service.tokenBroker.token(account: account, serverName: nil, need: .signedIn)
        service.reachability.answered(RelayHarness.address, pin: RelayHarness.serverPin)
        #expect(service.discovery.isBrowsing)
        #expect(service.tokenBroker.hasCached(GatewayAccountKey(account)))
        #expect(service.reachability.recent(pin: RelayHarness.serverPin) != nil)
        harness.client.stop()
        try #require(await harness.idleClock.waitForSleepers(1))
        #expect(!service.discovery.isBrowsing)
        #expect(!service.tokenBroker.hasCached(GatewayAccountKey(account)))
        #expect(service.reachability.recent(pin: RelayHarness.serverPin) == nil)
    }

    /// launchd starts a job at most once in 10 s (`launchd.plist(5)`, `ThrottleInterval`).
    @Test func theGraceOutlastsLaunchdsLimit() {
        #expect(GatewayService.idleGrace > .seconds(10))
    }
}
