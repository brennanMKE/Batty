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
/// the coordinator's events or an awaited call.
@Suite(.timeLimit(.minutes(1)))
nonisolated struct GatewayBelfryPairingEndToEndTests {
    /// Reads the coordinator's events in order.
    final class Events: @unchecked Sendable {
        private var iterator: AsyncStream<PairingCoordinator.Event>.AsyncIterator

        init(_ coordinator: PairingCoordinator) async {
            iterator = await coordinator.events().makeAsyncIterator()
        }

        func next(where predicate: (PairingCoordinator.Event) -> Bool) async -> PairingCoordinator.Event? {
            while let event = await iterator.next() {
                if predicate(event) { return event }
            }
            return nil
        }

        func request() async -> PairingCoordinator.Request? {
            guard case .request(let request)? = await next(where: { if case .request = $0 { true } else { false } }) else { return nil }
            return request
        }
    }

    private struct Setup {
        let harness: EndToEndHarness
        let coordinator: PairingCoordinator
        let events: Events
        let start: GatewayPairStart
    }

    private func setup(limits: PairingCoordinator.Limits = .init(), prepaired: Bool = false, open: Bool = true) async throws -> Setup {
        let harness = try await EndToEndHarness(pairing: limits, prepaired: prepaired)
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

    private func servers(_ harness: EndToEndHarness) async -> [GatewayPairedServer]? {
        guard case .success(.servers(let list)) = await harness.call(.servers) else { return nil }
        return list
    }

    @Test func pairingCodeMatchesTheServersAndConfirmStoresTheServer() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let request = try #require(await setup.events.request())
        #expect(offer.code == request.code)
        #expect(offer.code.count == 6)
        #expect(offer.serverPin == setup.harness.serverIdentity.pin.hex)
        #expect(offer.serverName == "loopback")
        #expect(!offer.alreadyPaired)
        #expect(request.deviceName == "Cameron")
        #expect(request.pin == setup.harness.gateway.pin)

        let harness = setup.harness
        async let confirmed = harness.call(.pairConfirm(handle: offer.handle, shortName: "loopback"))
        _ = await setup.events.next { $0 == .clientConfirmed(id: request.id) }
        _ = try await setup.coordinator.confirm(request.id)
        guard case .success(.paired(let server)) = await confirmed else {
            Issue.record("expected paired")
            await harness.shutdown()
            return
        }
        #expect(server.pin == harness.serverIdentity.pin.hex)
        #expect(server.shortName == "loopback")
        #expect(server.addresses == [setup.start.address])
        #expect(await servers(harness)?.map(\.pin) == [harness.serverIdentity.pin.hex])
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
        let request = try #require(await setup.events.request())
        let harness = setup.harness
        async let confirmed = harness.call(.pairConfirm(handle: offer.handle, shortName: "loopback"))
        _ = await setup.events.next { $0 == .clientConfirmed(id: request.id) }
        await setup.coordinator.reject(request.id)
        #expect(await confirmed == .failure(.belfry(.http(status: 409, message: "pairing was rejected on the server"))))
        #expect(await servers(harness) == [])
        await harness.shutdown()
    }

    @Test func clientCancelEndsTheServersRequest() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let request = try #require(await setup.events.request())
        #expect(await setup.harness.call(.pairCancel(handle: offer.handle)) == .success(.done))
        #expect(await setup.events.next { if case .failed = $0 { true } else { false } } == .failed(id: request.id, .cancelled))
        #expect(await servers(setup.harness) == [])
        await setup.harness.shutdown()
    }

    @Test func cancelWhileConfirmingEndsTheWait() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let request = try #require(await setup.events.request())
        let harness = setup.harness
        async let confirmed = harness.call(.pairConfirm(handle: offer.handle, shortName: "loopback"))
        _ = await setup.events.next { $0 == .clientConfirmed(id: request.id) }
        #expect(await harness.call(.pairCancel(handle: offer.handle)) == .success(.done))
        #expect(await confirmed == .failure(.belfry(.http(status: 409, message: "pairing was cancelled"))))
        #expect(await servers(harness) == [])
        await harness.shutdown()
    }

    @Test func appDisconnectCancelsThePairing() async throws {
        let setup = try await setup()
        _ = try await offer(setup)
        let request = try #require(await setup.events.request())
        setup.harness.client.stop()
        #expect(await setup.events.next { if case .failed = $0 { true } else { false } } == .failed(id: request.id, .cancelled))
        await setup.harness.shutdown()
    }

    @Test func expiredWindowIs409AndStoresNothing() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let request = try #require(await setup.events.request())
        let harness = setup.harness
        async let confirmed = harness.call(.pairConfirm(handle: offer.handle, shortName: "loopback"))
        _ = await setup.events.next { $0 == .clientConfirmed(id: request.id) }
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

    @Test func removeUnpairsLocallyAndLaterCallsAreNotPaired() async throws {
        let harness = try await EndToEndHarness()
        #expect(await harness.call(.remove(pin: harness.target.pin)) == .success(.done))
        #expect(await servers(harness) == [])
        #expect(await harness.call(.info(harness.target)) == .failure(.notPaired(pin: harness.target.pin)))
        await harness.shutdown()
    }
}
