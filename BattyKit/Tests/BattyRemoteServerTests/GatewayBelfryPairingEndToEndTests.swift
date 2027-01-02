// GatewayBelfryPairingEndToEndTests.swift

@testable import BattyGatewayTestSupport
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyGatewayCore
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Network
import Testing

/// The gateway's pairing path (`BelfryClients.livePINPairing`, real
/// `BelfryPINPairing` over mutual TLS) against a `BelfryServer` whose
/// `PairingCoordinator` the test plays the server's user on: it reads the PIN
/// the server shows from `currentPIN` and the coordinator's events. Every wait
/// is on an event or an awaited call, each bounded by `TestBounds.hangGuard`.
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

        func pinIssued() async -> PairingCoordinator.PINRequest? {
            guard case .pinIssued(let request)? = await next(where: { if case .pinIssued = $0 { true } else { false } }) else { return nil }
            return request
        }
    }

    private struct Setup {
        let harness: EndToEndHarness
        let coordinator: PairingCoordinator
        let events: Events
        let start: GatewayPairStart
    }

    private func setup(prepaired: Bool = false, open: Bool = true, offersPIN: Bool = true, claimedPairingPin: KeyPin? = nil,
                       account: AccountBinding? = nil) async throws -> Setup {
        let harness = try await EndToEndHarness(pairing: .init(), offersPIN: offersPIN, claimedPairingPin: claimedPairingPin,
                                                prepaired: prepaired, account: account)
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
            throw GatewayPairingsFixtures.RecordedFailure("expected an offer, got \(result)")
        }
        return offer
    }

    /// The PIN the server shows now. The server issues it before it answers, so it is set once
    /// the offer or a `newPIN` failure has arrived.
    private func shownPIN(_ setup: Setup) async throws -> String {
        guard let pin = await setup.coordinator.currentPIN else {
            await setup.harness.shutdown()
            throw GatewayPairingsFixtures.RecordedFailure("the server shows no PIN")
        }
        return pin
    }

    /// A 4-digit PIN that isn't `pin`.
    private func wrong(_ pin: String) -> String {
        pin == "0000" ? "1111" : "0000"
    }

    private func submit(_ setup: Setup, _ offer: GatewayPairingOffer, _ pin: String) async -> Result<GatewayReply, GatewayCallError> {
        await setup.harness.call(.pairSubmitPIN(handle: offer.handle, pin: pin, shortName: "loopback"))
    }

    private func servers(_ harness: EndToEndHarness) async -> [GatewayPairedServer]? {
        guard case .success(.servers(let list)) = await harness.call(.servers) else { return nil }
        return list
    }

    @Test func pairsByPINOverMutualTLS() async throws {
        let setup = try await setup()
        let harness = setup.harness
        let offer = try await offer(setup)
        #expect(offer.serverName == "loopback")
        #expect(offer.serverPin == harness.serverIdentity.pin.hex)
        #expect(offer.triesLeft == 3)
        #expect(!offer.alreadyPaired)
        let issued = try #require(await setup.events.pinIssued())
        #expect(issued.deviceName == "Cameron")
        #expect(issued.keyPin == harness.gateway.pin)
        #expect(issued.pin == (try await shownPIN(setup)))

        guard case .success(.paired(let server)) = await submit(setup, offer, issued.pin) else {
            Issue.record("expected paired")
            await harness.shutdown()
            return
        }
        #expect(server.pin == harness.serverIdentity.pin.hex)
        #expect(server.shortName == "loopback")
        #expect(server.addresses == [setup.start.address])
        #expect(server.details?.platform == EndToEndHarness.platform)
        #expect(harness.devices.device(for: harness.gateway.pin)?.name == "Cameron")
        #expect(await servers(harness)?.map(\.pin) == [harness.serverIdentity.pin.hex])
        guard case .success(.info(let info)) = await harness.call(.info(GatewayServerTarget(pin: server.pin))) else {
            Issue.record("expected info over mutual TLS once paired")
            await harness.shutdown()
            return
        }
        #expect(info.keyHash == harness.serverIdentity.pin.hex)
        await harness.shutdown()
    }

    @Test func wrongPINThenRightPINPairs() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let pin = try await shownPIN(setup)
        #expect(await submit(setup, offer, wrong(pin)) == .failure(.pairing(.wrongPIN(triesLeft: 2))))
        #expect(await servers(setup.harness) == [])
        guard case .success(.paired(let server)) = await submit(setup, offer, pin) else {
            Issue.record("expected the right PIN to pair after a wrong one")
            await setup.harness.shutdown()
            return
        }
        #expect(server.pin == setup.harness.serverIdentity.pin.hex)
        await setup.harness.shutdown()
    }

    @Test func threeWrongPINsGetANewPIN() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let first = try #require(await setup.events.pinIssued())
        #expect(await submit(setup, offer, wrong(first.pin)) == .failure(.pairing(.wrongPIN(triesLeft: 2))))
        #expect(await submit(setup, offer, wrong(first.pin)) == .failure(.pairing(.wrongPIN(triesLeft: 1))))
        #expect(await submit(setup, offer, wrong(first.pin)) == .failure(.pairing(.newPIN)))
        let second = try #require(await setup.events.pinIssued())
        #expect(second.id == first.id)
        #expect(second.triesLeft == 3)
        #expect(second.pin == (try await shownPIN(setup)))
        guard case .success(.paired) = await submit(setup, offer, second.pin) else {
            Issue.record("expected the new PIN to pair on the same pairing")
            await setup.harness.shutdown()
            return
        }
        await setup.harness.shutdown()
    }

    @Test func pinPairingIsRefusedWhenPairingIsNotOpen() async throws {
        let setup = try await setup(open: false)
        #expect(await setup.harness.call(.pairStart(setup.start)) == .failure(.pairing(.notOpen)))
        await setup.harness.shutdown()
    }

    /// A TCP listener on loopback that speaks no TLS: it answers each
    /// connection with a plain HTTP 400 and closes it, so the client's TLS
    /// handshake fails before any certificate is asked for.
    final class PlainHTTPListener: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "PlainHTTPListener")

        init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            let queue = queue
            listener.newConnectionHandler = { connection in
                connection.start(queue: queue)
                let reply = Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
            }
        }

        /// The bound port once the listener is ready, or `nil` if it failed.
        func start() async -> UInt16? {
            let listener = listener
            let queue = queue
            return await withCheckedContinuation { (continuation: CheckedContinuation<UInt16?, Never>) in
                let once = ResumeOnce(continuation)
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.resume(listener.port?.rawValue)
                    case .failed, .cancelled: once.resume(nil)
                    default: break
                    }
                }
                listener.start(queue: queue)
            }
        }

        func stop() {
            listener.cancel()
        }
    }

    /// A TLS failure before this Mac's certificate is sent is the URL error
    /// itself, not "pairing isn't open".
    @Test func aTLSFailureBeforeTheCertificateIsSentIsTransport() async throws {
        let setup = try await setup()
        let plain = try PlainHTTPListener()
        defer { plain.stop() }
        guard let port = await awaitBoundedValue({ await plain.start() }) ?? nil else {
            Issue.record("the plain listener didn't start")
            await setup.harness.shutdown()
            return
        }
        let start = GatewayPairStart(address: GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: port), deviceName: "Cameron")
        let result = await setup.harness.call(.pairStart(start))
        #expect(result != .failure(.pairing(.notOpen)))
        guard case .failure(.transport(let domain, _, _)) = result else {
            Issue.record("expected a transport failure, got \(result)")
            await setup.harness.shutdown()
            return
        }
        #expect(domain == NSURLErrorDomain)
        await setup.harness.shutdown()
    }

    @Test func aServerWithoutPairingPINIsTooOld() async throws {
        let setup = try await setup(offersPIN: false)
        #expect(await setup.harness.call(.pairStart(setup.start)) == .failure(.pairing(.serverTooOld)))
        await setup.harness.shutdown()
    }

    /// The server claims a key other than the one its TLS certificate carries, as a machine in
    /// the middle would: the pairing fails before any PIN is asked for, and nothing is stored.
    @Test func aServerClaimingAnotherKeyIsAKeyMismatch() async throws {
        let other = try DeviceIdentity.ephemeral(name: "other")
        let setup = try await setup(claimedPairingPin: other.pin)
        #expect(await setup.harness.call(.pairStart(setup.start)) == .failure(.pairing(.serverKeyMismatch)))
        #expect(await servers(setup.harness) == [])
        await setup.harness.shutdown()
    }

    @Test func cancelEndsTheServersPairing() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let issued = try #require(await setup.events.pinIssued())
        #expect(await setup.harness.call(.pairCancel(handle: offer.handle)) == .success(.done))
        #expect(await setup.events.next { if case .failed = $0 { true } else { false } } == .failed(id: issued.id, .cancelled))
        #expect(await setup.coordinator.currentPIN == nil)
        await setup.harness.shutdown()
    }

    @Test func aPINAfterTheWindowClosedIsWindowClosed() async throws {
        let setup = try await setup()
        let offer = try await offer(setup)
        let pin = try await shownPIN(setup)
        setup.harness.pairingClock.now = offer.expiresAt.addingTimeInterval(1)
        await setup.coordinator.expireIfNeeded()
        #expect(await submit(setup, offer, pin) == .failure(.pairing(.windowClosed)))
        #expect(await servers(setup.harness) == [])
        await setup.harness.shutdown()
    }

    @Test func rePairingAPairedServerIsOfferedAsAlreadyPaired() async throws {
        let setup = try await setup(prepaired: true)
        let offer = try await offer(setup)
        #expect(offer.alreadyPaired)
        #expect(await setup.harness.call(.pairCancel(handle: offer.handle)) == .success(.done))
        await setup.harness.shutdown()
    }

    // MARK: - Bound servers

    final class TokenAsks: @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        var count: Int { lock.withLock { asked } }
        func record() { lock.withLock { asked += 1 } }
    }

    /// The app is signed in and would answer any token ask, yet the gateway asks it for no
    /// token while pairing a bound server by PIN, so it has none to send; `BelfryPINPairing`
    /// takes no token, so nothing else could send one. One token-gated call after pairing asks
    /// once, which shows the counter is live.
    @Test func pairingABoundServerNeverSendsAToken() async throws {
        let issuer = TestOIDCIssuer()
        let setup = try await setup(account: issuer.binding(store: InMemoryAccountStore()))
        try await setup.harness.server.bindOwner(token: issuer.token())
        let asks = TokenAsks()
        setup.harness.client.answerTokenRequests { _ in
            asks.record()
            return .token(GatewayBearerToken(value: issuer.token(), expiresAt: EndToEndHarness.now.addingTimeInterval(3600), authTime: EndToEndHarness.now))
        }
        let offer = try await offer(setup)
        let pin = try await shownPIN(setup)
        #expect(await submit(setup, offer, wrong(pin)) == .failure(.pairing(.wrongPIN(triesLeft: 2))))
        guard case .success(.paired(let server)) = await submit(setup, offer, pin) else {
            Issue.record("expected a bound server to pair by PIN without a token")
            await setup.harness.shutdown()
            return
        }
        #expect(asks.count == 0)
        #expect(await setup.harness.call(.terminals(GatewayServerTarget(pin: server.pin), labels: [:])) == .success(.terminals([])))
        #expect(asks.count == 1)
        await setup.harness.shutdown()
    }
}
