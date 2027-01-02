// GatewayDataAddressTests.swift

@testable import BattyGatewayTestSupport
@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyGatewayCore
@testable import BattyKitTestSupport
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Where the gateway opens a server's data connection when the server has several addresses.
/// Each address has a fake server of its own.
nonisolated struct GatewayDataAddressTests {
    private static let silence = FakeBelfryServer.silence
    private static let lost = BelfryDataConnectionEnd.failed(code: nil, reason: "lost")
    private static let busy = BelfryDataConnectionEnd.policy(reason: "this device already has 2 data connections")

    private struct View {
        var handle: GatewayDataHandle
        var events: AsyncMailbox<GatewayDataEvent>
    }

    private struct Setup {
        let servers = AddressedServers()
        let harness: RelayHarness
        var lan: FakeBelfryServer { servers.server(GatewayRelayTests.lan.host) }
        var tail: FakeBelfryServer { servers.server(GatewayRelayTests.tail.host) }
        var bonjour: FakeBelfryServer { servers.server(GatewayRelayTests.bonjour.host) }
        var clock: TestClock { harness.dataClock }
        /// How often a data connection was asked for at the LAN and the tailnet address.
        var opens: [Int] { [lan.dataLinkOpenCount, tail.dataLinkOpenCount] }

        init(_ addresses: [GatewayServerAddress] = [GatewayRelayTests.lan, GatewayRelayTests.tail]) async throws {
            harness = try RelayHarness(seedAddress: addresses[0], makeClient: servers.factory)
            for address in addresses.dropFirst() {
                try harness.folder.store().save(PairedDevice(pin: RelayHarness.serverPin, name: "mini", pairedAt: Date(timeIntervalSince1970: 1_800_000_000)), address: address)
            }
            try await harness.connect()
        }

        func view(_ source: String = "a", target: GatewayServerTarget = RelayHarness.target) -> View {
            let events = AsyncMailbox<GatewayDataEvent>()
            return View(handle: harness.client.openData(target: target, open: CounterDataService.open(source: source)) { events.put($0) }, events: events)
        }

        /// The search has asked the silent LAN address, and its two limits run.
        func searching() async throws {
            try #require(await lan.entered.next() == GatewayDataAddressTests.silence)
            try #require(await clock.waitForSleepers(2))
        }

        func network(online: Bool) async throws {
            #expect(try await harness.call(.networkChanged(online: online)).get() == .done)
        }

        /// A data request answers from the hub's queue, so every message sent before it was handled.
        func settle() async {
            #expect(await harness.call(.dataRequest(subscriptionID: 999, DataRequest(name: "echo"))) == .failure(.dataSubscriptionNotLive))
        }

        /// Lets the one scheduled wait run out, checking that it lasts exactly `delay`.
        func runWait(_ delay: Duration) async throws {
            try #require(await clock.waitForSleepers(1))
            #expect(clock.pendingCount == 1)
            #expect(await clock.advance(by: delay - .milliseconds(1)) == 0)
            #expect(await clock.advance(by: .milliseconds(1)) == 1)
        }
    }

    private func expectOpened(_ view: View, _ comment: Comment? = nil) async throws {
        let event = await view.events.next()
        try #require(event == .opened(GatewayDataRelayTests.opened, epoch: "e1"), comment)
    }

    private func interrupted(_ view: View) async throws -> GatewayDataInterrupted {
        let event = await view.events.next()
        var interruption: GatewayDataInterrupted?
        if case .interrupted(let value)? = event { interruption = value }
        return try #require(interruption, "expected an interruption, got \(String(describing: event))")
    }

    @Test func aSilentAddressDoesNotHoldUpTheViews() async throws {
        let setup = try await Setup()
        setup.lan.gate(Self.silence)
        let views = [setup.view("a"), setup.view("b")]
        try await setup.searching()
        await setup.clock.advance(by: .seconds(1))
        for view in views { try await expectOpened(view) }
        #expect(setup.lan.calls == [.info])
        #expect(setup.opens == [0, 1])
        #expect(setup.clock.pendingCount == 0)
        setup.harness.client.stop()
    }

    @Test func aDropGoesBackToTheAddressThatWorked() async throws {
        let setup = try await Setup()
        let view = setup.view()
        try await expectOpened(view)
        let link = try #require(setup.lan.dataLinks.buffered.first)
        link.end(Self.lost)
        #expect(try await interrupted(view).attempt == 1)
        try await setup.runWait(.seconds(1))
        try await expectOpened(view)
        #expect(setup.opens == [2, 0])
        #expect(setup.tail.calls.isEmpty)
        setup.harness.client.stop()
    }

    /// The address that worked is silent now: the lost connection must not count as a recent answer.
    @Test func aDropFromAnAddressThatFallsSilentFindsTheOther() async throws {
        let setup = try await Setup()
        let view = setup.view()
        try await expectOpened(view)
        setup.lan.gate(Self.silence)
        try #require(setup.lan.dataLinks.buffered.first).end(Self.lost)
        #expect(try await interrupted(view).attempt == 1)
        try await setup.runWait(.seconds(1))
        try await setup.searching()
        await setup.clock.advance(by: .seconds(1))
        try await expectOpened(view)
        #expect(setup.opens == [1, 1])
        setup.harness.client.stop()
    }

    @Test(arguments: [busy, .restarting(reason: "server restarting"), .http(status: 503), .failed(code: 1011, reason: "internal error")])
    func aBusyServerIsAskedAgainAtTheSameAddress(end: BelfryDataConnectionEnd) async throws {
        let setup = try await Setup()
        for _ in 0..<2 { setup.lan.failNextLink(with: BelfryDataError.disconnected(end)) }
        let view = setup.view()
        for (attempt, delay) in [(1, Duration.seconds(1)), (2, .seconds(2))] {
            #expect(try await interrupted(view).attempt == attempt)
            try await setup.runWait(delay)
        }
        try await expectOpened(view)
        #expect(setup.opens == [3, 0])
        // The address answered, so it isn't looked for again.
        #expect(setup.lan.calls == [.info])
        #expect(setup.tail.calls.isEmpty)
        setup.harness.client.stop()
    }

    /// The address that answered a moment ago is dead now, so the try there would last a minute.
    @Test func aNetworkChangeEndsATryAtADeadAddress() async throws {
        let setup = try await Setup()
        setup.lan.gate(FakeBelfryServer.dataLinkGate)
        let view = setup.view()
        try #require(await setup.lan.entered.next() == FakeBelfryServer.dataLinkGate)
        setup.lan.gate(Self.silence)
        try await setup.network(online: true)
        #expect(await setup.lan.cancelled.next() == FakeBelfryServer.dataLinkGate)
        try await setup.searching()
        await setup.clock.advance(by: .seconds(1))
        try await expectOpened(view)
        #expect(setup.opens == [1, 1])
        setup.harness.client.stop()
    }

    @Test func aNetworkChangeEndsATryNobodySees() async throws {
        let setup = try await Setup()
        setup.lan.gate(FakeBelfryServer.dataLinkGate)
        let view = setup.view()
        try #require(await setup.lan.entered.next() == FakeBelfryServer.dataLinkGate)
        view.handle.pause()
        setup.lan.gate(Self.silence)
        try await setup.network(online: true)
        #expect(await setup.lan.cancelled.next() == FakeBelfryServer.dataLinkGate)
        #expect(setup.clock.pendingCount == 0)
        #expect(setup.opens == [1, 0])
        view.handle.resume()
        try await setup.searching()
        await setup.clock.advance(by: .seconds(1))
        try await expectOpened(view)
        setup.harness.client.stop()
    }

    @Test func aNetworkChangeStartsTheSearchOver() async throws {
        let setup = try await Setup()
        setup.lan.gate(Self.silence)
        let view = setup.view()
        try await setup.searching()
        try await setup.network(online: true)
        #expect(await setup.lan.cancelled.next() == Self.silence)
        try await setup.searching()
        await setup.clock.advance(by: .seconds(1))
        try await expectOpened(view)
        #expect(setup.lan.calls == [.info, .info])
        #expect(setup.opens == [0, 1])
        setup.harness.client.stop()
    }

    @Test func onlyOneDataConnectionIsOpenedWhileSearching() async throws {
        let setup = try await Setup()
        setup.lan.gate(Self.silence)
        setup.tail.gate(Self.silence)
        let views = [setup.view("a"), setup.view("b"), setup.view("c")]
        try await setup.searching()
        await setup.clock.advance(by: .seconds(1))
        try #require(await setup.tail.entered.next() == Self.silence)
        #expect(setup.opens == [0, 0])
        for server in [setup.lan, setup.tail] {
            // Once for `info`, once for the data connection.
            server.release(Self.silence)
            server.release(Self.silence)
        }
        for view in views { try await expectOpened(view) }
        #expect(setup.opens.reduce(0, +) == 1)
        setup.harness.client.stop()
    }

    @Test func aNewTryWaitsUntilTheLastOneIsOver() async throws {
        let setup = try await Setup([GatewayRelayTests.lan])
        let gate = TestTeardownReapGate()
        defer { gate.open() }
        let late = FakeBelfryDataLink()
        setup.lan.holdNextLink(at: gate)
        setup.lan.queueLink(late)
        let view = setup.view()
        try #require(await gate.waitForParkedWaiter())
        try await setup.network(online: true)
        await setup.settle()
        #expect(setup.lan.dataLinkOpenCount == 1)
        gate.open()
        #expect(await setup.lan.dataLinkOpens.next(where: { $0 == 2 }) == 2)
        #expect(late.isClosed)
        try await expectOpened(view)
        #expect(late.openAttemptCount == 0)
        setup.harness.client.stop()
    }

    /// Closing the only view forgets the link, and the next view makes a new one.
    @Test func aNewViewWaitsUntilTheClosedViewsTryIsOver() async throws {
        let setup = try await Setup([GatewayRelayTests.lan])
        let gate = TestTeardownReapGate()
        defer { gate.open() }
        let late = FakeBelfryDataLink()
        setup.lan.holdNextLink(at: gate)
        setup.lan.queueLink(late)
        let closed = setup.view("a")
        try #require(await gate.waitForParkedWaiter())
        closed.handle.close()
        let view = setup.view("b")
        await setup.settle()
        #expect(setup.lan.dataLinkOpenCount == 1)
        gate.open()
        #expect(await setup.lan.dataLinkOpens.next(where: { $0 == 2 }) == 2)
        #expect(late.isClosed)
        try await expectOpened(view)
        setup.harness.client.stop()
    }

    @Test func closingTheOnlyVisibleViewEndsTheSearch() async throws {
        let setup = try await Setup()
        setup.lan.gate(Self.silence)
        let visible = setup.view("a")
        let hidden = setup.view("b")
        hidden.handle.pause()
        try await setup.searching()
        visible.handle.close()
        await setup.settle()
        #expect(setup.lan.cancelled.buffered == [Self.silence])
        #expect(await setup.clock.advance(by: .seconds(60)) == 0)
        #expect(setup.opens == [0, 0])
        hidden.handle.resume()
        try await setup.searching()
        await setup.clock.advance(by: .seconds(1))
        try await expectOpened(hidden)
        #expect(setup.opens == [0, 1])
        setup.harness.client.stop()
    }

    @Test func hidingEveryViewDuringTheSearchOpensNothing() async throws {
        let setup = try await Setup()
        setup.lan.gate(Self.silence)
        let view = setup.view()
        try await setup.searching()
        view.handle.pause()
        #expect(await setup.lan.cancelled.next() == Self.silence)
        await setup.settle()
        #expect(await setup.clock.advance(by: .seconds(60)) == 0)
        #expect(setup.opens == [0, 0])
        #expect(setup.tail.calls.isEmpty)
        view.handle.resume()
        try await setup.searching()
        await setup.clock.advance(by: .seconds(1))
        try await expectOpened(view)
        #expect(setup.opens == [0, 1])
        setup.harness.client.stop()
    }

    @Test(arguments: [false, true])
    func closingOrUnpairingDuringTheSearchOpensNothing(unpair: Bool) async throws {
        let setup = try await Setup()
        setup.lan.gate(Self.silence)
        let view = setup.view()
        try await setup.searching()
        if unpair {
            _ = try await setup.harness.call(.remove(pin: RelayHarness.serverPin.hex)).get()
            #expect(await view.events.next() == .ended(.failed(.notPaired(pin: RelayHarness.serverPin.hex))))
        } else {
            view.handle.close()
        }
        #expect(await setup.lan.cancelled.next() == Self.silence)
        await setup.settle()
        #expect(await setup.clock.advance(by: .seconds(60)) == 0)
        #expect(setup.opens == [0, 0])
        setup.harness.client.stop()
    }

    @Test func goingOfflineDuringTheSearchOpensNothing() async throws {
        let setup = try await Setup()
        setup.lan.gate(Self.silence)
        let view = setup.view()
        try await setup.searching()
        try await setup.network(online: false)
        let interruption = try await interrupted(view)
        #expect(!interruption.retrying)
        #expect(interruption.error == GatewayCallError(URLError(.notConnectedToInternet)))
        #expect(await setup.lan.cancelled.next() == Self.silence)
        #expect(await setup.clock.advance(by: .seconds(60)) == 0)
        #expect(setup.opens == [0, 0])
        try await setup.network(online: true)
        try await setup.searching()
        await setup.clock.advance(by: .seconds(1))
        try await expectOpened(view)
        setup.harness.client.stop()
    }

    @Test func aFailedSearchCountsAsOneTry() async throws {
        let setup = try await Setup()
        setup.lan.gate(Self.silence)
        setup.tail.gate(Self.silence)
        let view = setup.view()
        for (attempt, delay) in [(1, Duration.seconds(1)), (2, .seconds(2)), (3, .seconds(4))] {
            try await setup.searching()
            await setup.clock.advance(by: .seconds(1))
            try #require(await setup.tail.entered.next() == Self.silence)
            #expect(await setup.clock.advance(by: .seconds(14)) == 1)
            let interruption = try await interrupted(view)
            #expect(interruption.attempt == attempt)
            #expect(interruption.retrying)
            #expect(interruption.error == GatewayCallError(URLError(.timedOut)))
            try await setup.runWait(delay)
        }
        #expect(setup.opens == [0, 0])
        setup.harness.client.stop()
    }

    @Test func oneAddressIsNeverSearched() async throws {
        let setup = try await Setup([GatewayRelayTests.lan])
        let view = setup.view()
        try await expectOpened(view)
        try #require(setup.lan.dataLinks.buffered.first).end(Self.lost)
        #expect(try await interrupted(view).attempt == 1)
        try await setup.runWait(.seconds(1))
        try await expectOpened(view)
        #expect(setup.lan.calls.isEmpty)
        #expect(setup.lan.dataLinkOpenCount == 2)
        setup.harness.client.stop()

        let named = try await Setup()
        let other = named.view(target: GatewayServerTarget(pin: RelayHarness.serverPin.hex, address: GatewayRelayTests.tail))
        try await expectOpened(other)
        #expect(named.tail.calls.isEmpty)
        #expect(named.opens == [0, 1])
        named.harness.client.stop()
    }

    /// Every address answers `info`, and none opens a data connection at first.
    @Test func anAddressThatOpensNothingIsTriedLast() async throws {
        let setup = try await Setup([GatewayRelayTests.lan, GatewayRelayTests.tail, GatewayRelayTests.bonjour])
        for server in [setup.lan, setup.tail, setup.bonjour] { server.failNextLink(with: BelfryDataError.disconnected(Self.lost)) }
        let view = setup.view()
        let expected = [[1, 0, 0], [1, 1, 0], [1, 1, 1]]
        for (index, delay) in [Duration.seconds(1), .seconds(2), .seconds(4)].enumerated() {
            #expect(try await interrupted(view).attempt == index + 1)
            #expect(setup.opens + [setup.bonjour.dataLinkOpenCount] == expected[index])
            try await setup.runWait(delay)
        }
        try await expectOpened(view)
        #expect(setup.opens + [setup.bonjour.dataLinkOpenCount] == [2, 1, 1])
        setup.harness.client.stop()
    }
}
