// GatewayBelfryPairingEndToEndTests.swift

@testable import BattyKit
import BattyGatewayCore
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Testing

/// The gateway's pairing path (`BelfryClients.livePairing`, real
/// `BelfryPairing` over mutual TLS) against a `BelfryServer` whose
/// `PairingCoordinator` the test plays the server's user on. Every wait is on
/// the coordinator's events or an awaited call, each bounded by
/// `TestBounds.hangGuard`.
nonisolated struct GatewayBelfryPairingEndToEndTests {
    /// Reads the coordinator's events in order, each read bounded.
    final class Events: @unchecked Sendable {
        private let mailbox = AsyncMailbox<PairingCoordinator.Event>()
        private let pump: Task<Void, Never>

        init(_ coordinator: PairingCoordinator) async {
            // Subscribed before init returns, so events after `open()` are buffered.
            let stream = await coordinator.events()
            let mailbox = mailbox
            pump = Task { for await event in stream { mailbox.put(event) } }
        }

        deinit { pump.cancel() }

        func next(bound: TimeInterval = TestBounds.hangGuard, where predicate: (PairingCoordinator.Event) -> Bool) async -> PairingCoordinator.Event? {
            while let event = await mailbox.next(bound: bound) {
                if predicate(event) { return event }
            }
            return nil
        }

        func request(bound: TimeInterval = TestBounds.hangGuard) async -> PairingCoordinator.Request? {
            guard case .request(let request)? = await next(bound: bound, where: { if case .request = $0 { true } else { false } }) else { return nil }
            return request
        }
    }

    private struct Setup {
        let harness: EndToEndHarness
        let coordinator: PairingCoordinator
        let events: Events
        let start: GatewayPairStart
    }

    private func setup(limits: PairingCoordinator.Limits = .init(), prepaired: Bool = false, open: Bool = true,
                       account: AccountBinding? = nil) async throws -> Setup {
        let harness = try await EndToEndHarness(pairing: limits, prepaired: prepaired, account: account)
        let coordinator = try #require(harness.coordinator)
        let events = await Events(coordinator)
        if open { await coordinator.open() }
        let address = GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: harness.port)
        return Setup(harness: harness, coordinator: coordinator, events: events, start: GatewayPairStart(address: address, deviceName: "Cameron"))
    }

    private func offer(_ setup: Setup) async throws -> GatewayPairingOffer {
        let result = await setup.harness.call(.pairStart(setup.start))
        guard case .success(.pairing(let offer)) = result else {
            await setup.harness.shutdown()
            throw GatewayPairingsTests.RecordedFailure("expected an offer, got \(result)")
        }
        return offer
    }

    private func awaitRequest(_ setup: Setup) async throws -> PairingCoordinator.Request {
        guard let request = await setup.events.request() else {
            await setup.harness.shutdown()
            throw GatewayPairingsTests.RecordedFailure("the server saw no pairing request within TestBounds.hangGuard")
        }
        return request
    }

    /// On failure, records it and shuts the harness down, which fails any
    /// outstanding `pairConfirm` so the caller's `async let` returns.
    private func awaitClientConfirmed(_ setup: Setup, _ request: PairingCoordinator.Request) async -> Bool {
        guard await setup.events.next(where: { $0 == .clientConfirmed(id: request.id) }) != nil else {
            Issue.record("the server never saw the client confirm")
            await setup.harness.shutdown()
            return false
        }
        return true
    }

    private func servers(_ harness: EndToEndHarness) async -> [GatewayPairedServer]? {
        guard case .success(.servers(let list)) = await harness.call(.servers) else { return nil }
        return list
    }

    @Test func pairingCodeMatchesTheServersAndConfirmStoresTheServer() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let request = try await awaitRequest(setup)
        #expect(offer.code == request.code)
        #expect(offer.code.count == 6)
        #expect(offer.serverPin == setup.harness.serverIdentity.pin.hex)
        #expect(offer.serverName == "loopback")
        #expect(!offer.alreadyPaired)
        #expect(request.deviceName == "Cameron")
        #expect(request.pin == setup.harness.gateway.pin)

        let harness = setup.harness
        async let confirmed = harness.call(.pairConfirm(handle: offer.handle, shortName: "loopback"))
        guard await awaitClientConfirmed(setup, request) else { return }
        _ = try await setup.coordinator.confirm(request.id)
        guard case .success(.paired(let server)) = await confirmed else {
            Issue.record("expected paired")
            await harness.shutdown()
            return
        }
        #expect(server.pin == harness.serverIdentity.pin.hex)
        #expect(server.shortName == "loopback")
        #expect(server.addresses == [setup.start.address])
        #expect(server.details?.platform == EndToEndHarness.platform)
        #expect(server.details?.capabilities == EndToEndHarness.servedCapabilities)
        #expect(await servers(harness)?.map(\.pin) == [harness.serverIdentity.pin.hex])
        #expect(await servers(harness)?.first?.details?.platform == EndToEndHarness.platform)
        guard case .success(.info(let info)) = await harness.call(.info(GatewayServerTarget(pin: server.pin))) else {
            Issue.record("expected info over mutual TLS once paired")
            await harness.shutdown()
            return
        }
        #expect(info.keyHash == harness.serverIdentity.pin.hex)
        await harness.shutdown()
    }

    @Test func serverRejectionIs409AndStoresNothing() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let request = try await awaitRequest(setup)
        let harness = setup.harness
        async let confirmed = harness.call(.pairConfirm(handle: offer.handle, shortName: "loopback"))
        guard await awaitClientConfirmed(setup, request) else { return }
        await setup.coordinator.reject(request.id)
        #expect(await confirmed == .failure(.belfry(.http(status: 409, message: "pairing was rejected on the server"))))
        #expect(await servers(harness) == [])
        await harness.shutdown()
    }

    @Test func clientCancelEndsTheServersRequest() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let request = try await awaitRequest(setup)
        #expect(await setup.harness.call(.pairCancel(handle: offer.handle)) == .success(.done))
        #expect(await setup.events.next { if case .failed = $0 { true } else { false } } == .failed(id: request.id, .cancelled))
        #expect(await servers(setup.harness) == [])
        await setup.harness.shutdown()
    }

    @Test func cancelWhileConfirmingEndsTheWait() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let request = try await awaitRequest(setup)
        let harness = setup.harness
        async let confirmed = harness.call(.pairConfirm(handle: offer.handle, shortName: "loopback"))
        guard await awaitClientConfirmed(setup, request) else { return }
        #expect(await harness.call(.pairCancel(handle: offer.handle)) == .success(.done))
        #expect(await confirmed == .failure(.belfry(.http(status: 409, message: "pairing was cancelled"))))
        #expect(await servers(harness) == [])
        await harness.shutdown()
    }

    @Test func appDisconnectCancelsThePairing() async throws {
        let setup = try await setup()
        _ = try await offer(setup)
        let request = try await awaitRequest(setup)
        setup.harness.client.stop()
        #expect(await setup.events.next { if case .failed = $0 { true } else { false } } == .failed(id: request.id, .cancelled))
        await setup.harness.shutdown()
    }

    @Test func expiredWindowIs409AndStoresNothing() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let request = try await awaitRequest(setup)
        let harness = setup.harness
        async let confirmed = harness.call(.pairConfirm(handle: offer.handle, shortName: "loopback"))
        guard await awaitClientConfirmed(setup, request) else { return }
        harness.pairingClock.now = offer.expiresAt.addingTimeInterval(1)
        await setup.coordinator.expireIfNeeded()
        #expect(await confirmed == .failure(.belfry(.http(status: 409, message: "the pairing window closed"))))
        #expect(await servers(harness) == [])
        await harness.shutdown()
    }

    @Test func tooManyAttemptsIs429() async throws {
        let setup = try await setup(limits: .init(maxAttempts: 1))
        let offer = try await offer(setup)
        #expect(await setup.harness.call(.pairCancel(handle: offer.handle)) == .success(.done))
        let second = await setup.harness.call(.pairStart(setup.start))
        guard case .failure(.belfry(.http(status: 429, _))) = second else {
            Issue.record("expected 429, got \(second)")
            await setup.harness.shutdown()
            return
        }
        await setup.harness.shutdown()
    }

    @Test func closedWindowIsATransportError() async throws {
        let setup = try await setup(open: false)
        let result = await setup.harness.call(.pairStart(setup.start))
        guard case .failure(.transport(let domain, _, _)) = result else {
            Issue.record("expected a transport error, got \(result)")
            await setup.harness.shutdown()
            return
        }
        #expect(domain == NSURLErrorDomain)
        await setup.harness.shutdown()
    }

    @Test func rePairingAPairedServerIsOfferedAsAlreadyPaired() async throws {
        let setup = try await setup(prepaired: true)
        let offer = try await offer(setup)
        #expect(offer.alreadyPaired)
        #expect(await setup.harness.call(.pairCancel(handle: offer.handle)) == .success(.done))
        await setup.harness.shutdown()
    }

    @Test func eventsWaitReturnsNilAtItsBoundWhenNoRequestArrives() async throws {
        let setup = try await setup(open: false)
        #expect(await setup.events.request(bound: 0.2) == nil)
        await setup.harness.shutdown()
    }

    @Test func unansweredCallFailsAtItsBoundWithTheGuardsReason() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        _ = try await awaitRequest(setup)
        let harness = setup.harness
        let result = await harness.call(.pairConfirm(handle: offer.handle, shortName: "loopback"), bound: 0.2)
        #expect(result == .failure(.gatewayUnavailable(reason: EndToEndHarness.hangGuardReason)))
        #expect(await harness.call(.pairCancel(handle: offer.handle)) == .success(.done))
        await harness.shutdown()
    }

    @Test func removeUnpairsLocallyAndLaterCallsAreNotPaired() async throws {
        let harness = try await EndToEndHarness()
        #expect(await harness.call(.remove(pin: harness.target.pin)) == .success(.done))
        #expect(await servers(harness) == [])
        #expect(await harness.call(.info(harness.target)) == .failure(.notPaired(pin: harness.target.pin)))
        await harness.shutdown()
    }

    // MARK: - Bound servers

    /// Counts reads of the account record. `AccountBinding.verify` reads it only after it has
    /// found a bearer token in the request, so an unchanged count means none reached the server.
    final class CountingAccountStore: AccountStore, @unchecked Sendable {
        private let base = InMemoryAccountStore()
        private let lock = NSLock()
        private var count = 0

        var loads: Int { lock.withLock { count } }

        func load() -> AccountRecord {
            lock.withLock { count += 1 }
            return base.load()
        }

        func update(_ change: (inout AccountRecord) -> Void) throws {
            base.update(change)
        }
    }

    final class TokenAsks: @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        var count: Int { lock.withLock { asked } }
        func record() { lock.withLock { asked += 1 } }
    }

    /// The app is signed in and would answer any token ask, yet pairing a bound server fails
    /// without asking it, and no bearer token reaches the server, also when the user tries again
    /// after the refusal.
    @Test func pairingABoundServerNeverSendsAToken() async throws {
        let issuer = TestOIDCIssuer()
        let store = CountingAccountStore()
        let setup = try await setup(account: issuer.binding(store: store))
        try await setup.harness.server.bindOwner(token: issuer.token())
        let asks = TokenAsks()
        setup.harness.client.answerTokenRequests { _ in
            asks.record()
            return .token(GatewayBearerToken(value: issuer.token(), expiresAt: EndToEndHarness.now.addingTimeInterval(3600), authTime: EndToEndHarness.now))
        }
        let loadsBefore = store.loads
        for _ in 0..<2 {
            #expect(await setup.harness.call(.pairStart(setup.start)) == .failure(.pairing(.boundToAccount)))
        }
        #expect(asks.count == 0)
        #expect(store.loads == loadsBefore)
        await setup.harness.shutdown()
    }
}
