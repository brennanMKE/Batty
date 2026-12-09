// GatewayPairingsTests.swift

@testable import BattyGatewayCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A pairing whose `confirm` answers only when the test says so.
nonisolated final class FakePairingSession: GatewayPairingSession, @unchecked Sendable {
    let serverName: String
    let serverPin: KeyPin
    let code = "123456"
    let expiresAt: Date
    let confirms = AsyncMailbox<Void>()
    let cancels = AsyncMailbox<Void>()
    private let answers = AsyncMailbox<Result<PairedDevice, any Error>>()

    init(serverName: String = "Gordon's Mac mini", pin: String = "aa11", expiresAt: Date) {
        self.serverName = serverName
        serverPin = KeyPin(hex: pin)
        self.expiresAt = expiresAt
    }

    func answer(_ result: Result<PairedDevice, any Error>) {
        answers.put(result)
    }

    func confirm() async throws -> PairedDevice {
        confirms.put(())
        guard let result = await answers.next() else { throw CancellationError() }
        return try result.get()
    }

    func cancel() async {
        cancels.put(())
    }
}

nonisolated final class FakePairingStarter: @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [Result<FakePairingSession, any Error>] = []
    private(set) var deviceNames: [String] = []

    func enqueue(_ result: Result<FakePairingSession, any Error>) {
        lock.withLock { queued.append(result) }
    }

    var starter: BelfryPairingStarter {
        { [self] _, _, deviceName in
            let next = lock.withLock {
                deviceNames.append(deviceName)
                return queued.removeFirst()
            }
            return try next.get()
        }
    }
}

nonisolated final class NowBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) {
        self.value = value
    }

    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

@Suite(.timeLimit(.minutes(1)))
nonisolated struct GatewayPairingsTests {
    static let now = Date(timeIntervalSince1970: 1_850_000_000)
    static let address = GatewayServerAddress(kind: .manual, host: "gordon.tail1234.ts.net", port: 7632)
    static let start = GatewayPairStart(address: address, deviceName: "Cameron")

    let folder = PairedServerFolder()
    let starter = FakePairingStarter()
    let clock = NowBox(GatewayPairingsTests.now)
    let identity: DeviceIdentity
    let pairings: GatewayPairings

    init() throws {
        identity = try DeviceIdentity.ephemeral(name: "gateway")
        let clock = clock
        pairings = GatewayPairings(startPairing: starter.starter, now: { clock.now })
    }

    private func session(pin: String = "aa11") -> FakePairingSession {
        let session = FakePairingSession(pin: pin, expiresAt: Self.now.addingTimeInterval(120))
        starter.enqueue(.success(session))
        return session
    }

    private func offer(_ result: GatewayResult) throws -> GatewayPairingOffer {
        guard case .success(.pairing(let offer)) = result else {
            throw RecordedFailure("expected an offer, got \(result)")
        }
        return offer
    }

    struct RecordedFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    @Test func startOffersTheServersCodeAndNoticesAnExistingPairing() async throws {
        let store = try folder.store()
        try store.save(PairedDevice(pin: KeyPin(hex: "aa11"), name: "old", pairedAt: Self.now), address: nil)
        _ = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        #expect(offer.code == "123456")
        #expect(offer.serverPin == "aa11")
        #expect(offer.serverName == "Gordon's Mac mini")
        #expect(offer.alreadyPaired)
        #expect(starter.deviceNames == ["Cameron"])
    }

    @Test func deviceNameOutsideOneTo64IsRefusedWithoutContactingTheServer() async throws {
        let store = try folder.store()
        let blank = GatewayPairStart(address: Self.address, deviceName: "   ")
        #expect(await pairings.start(blank, clientID: 1, identity: identity, store: store) == .failure(.other("This Mac's name must be 1 to 64 characters.")))
        let long = GatewayPairStart(address: Self.address, deviceName: String(repeating: "m", count: 65))
        #expect(await pairings.start(long, clientID: 1, identity: identity, store: store) == .failure(.other("This Mac's name must be 1 to 64 characters.")))
        #expect(starter.deviceNames.isEmpty)
    }

    @Test func belfryPairingErrorsMapToPairingFailures() async throws {
        let store = try folder.store()
        for (error, expected) in [(BelfryPairingError.serverKeyMismatch, GatewayPairingError.serverKeyMismatch), (.noServerKey, .noServerKey), (.signingFailed, .signingFailed)] {
            starter.enqueue(.failure(error))
            #expect(await pairings.start(Self.start, clientID: 1, identity: identity, store: store) == .failure(.pairing(expected)))
        }
        starter.enqueue(.failure(BelfryClientError.http(status: 429, message: "too many pairing attempts")))
        #expect(await pairings.start(Self.start, clientID: 1, identity: identity, store: store) == .failure(.belfry(.http(status: 429, message: "too many pairing attempts"))))
    }

    @Test func confirmSavesTheServerWithItsAddressAndShortName() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        session.answer(.success(PairedDevice(pin: KeyPin(hex: "aa11"), name: "Gordon's Mac mini", pairedAt: Self.now)))
        let result = await pairings.confirm(handle: offer.handle, shortName: "gordon", clientID: 1, store: store)
        guard case .success(.paired(let server)) = result else {
            Issue.record("expected paired, got \(result)")
            return
        }
        #expect(server.pin == "aa11")
        #expect(server.shortName == "gordon")
        #expect(server.addresses == [Self.address])
        #expect(pairings.count == 0)
    }

    @Test func invalidShortNameIsRefusedBeforeConfirmAndThePairingStaysOpen() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        #expect(await pairings.confirm(handle: offer.handle, shortName: "Gor don", clientID: 1, store: store) == .failure(.invalidName(name: "Gor don")))
        #expect(pairings.count == 1)
        session.answer(.success(PairedDevice(pin: KeyPin(hex: "aa11"), name: "mini", pairedAt: Self.now)))
        guard case .success(.paired) = await pairings.confirm(handle: offer.handle, shortName: "gordon", clientID: 1, store: store) else {
            Issue.record("expected the second confirm to pair")
            return
        }
        #expect(await session.confirms.next() != nil)
        #expect(session.confirms.buffered.isEmpty)
    }

    @Test func takenShortNameIsRefusedBeforeConfirmCaseInsensitively() async throws {
        let store = try folder.store()
        try store.save(PairedDevice(pin: KeyPin(hex: "bb22"), name: "other", pairedAt: Self.now), address: nil, shortName: "gordon")
        _ = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        #expect(await pairings.confirm(handle: offer.handle, shortName: "gordon", clientID: 1, store: store) == .failure(.nameTaken(name: "gordon")))
        #expect(pairings.count == 1)
    }

    @Test func rePairingMayKeepItsOwnShortName() async throws {
        let store = try folder.store()
        try store.save(PairedDevice(pin: KeyPin(hex: "aa11"), name: "mini", pairedAt: Self.now), address: nil, shortName: "gordon")
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        session.answer(.success(PairedDevice(pin: KeyPin(hex: "aa11"), name: "mini", pairedAt: Self.now)))
        guard case .success(.paired(let server)) = await pairings.confirm(handle: offer.handle, shortName: "gordon", clientID: 1, store: store) else {
            Issue.record("expected paired")
            return
        }
        #expect(server.shortName == "gordon")
    }

    @Test func rejectionIsReturnedAndNothingIsStored() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        session.answer(.failure(BelfryClientError.http(status: 409, message: "pairing was rejected on the server")))
        #expect(await pairings.confirm(handle: offer.handle, shortName: "gordon", clientID: 1, store: store)
            == .failure(.belfry(.http(status: 409, message: "pairing was rejected on the server"))))
        #expect(store.servers().isEmpty)
        #expect(pairings.count == 0)
    }

    @Test func unknownOrOtherClientsHandleIsRefused() async throws {
        let store = try folder.store()
        _ = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        let refused = GatewayResult.failure(.other("That pairing is no longer in progress."))
        #expect(await pairings.confirm(handle: "nope", shortName: "gordon", clientID: 1, store: store) == refused)
        #expect(await pairings.confirm(handle: offer.handle, shortName: "gordon", clientID: 2, store: store) == refused)
        #expect(await pairings.cancel(handle: offer.handle, clientID: 2) == .success(.done))
        #expect(pairings.count == 1)
    }

    @Test func cancelEndsThePairingOnTheServerAndIsIdempotent() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        #expect(await pairings.cancel(handle: offer.handle, clientID: 1) == .success(.done))
        #expect(await session.cancels.next() != nil)
        #expect(await pairings.cancel(handle: offer.handle, clientID: 1) == .success(.done))
        #expect(pairings.count == 0)
    }

    @Test func disconnectCancelsOnlyThatClientsPairings() async throws {
        let store = try folder.store()
        let mine = session(pin: "aa11")
        _ = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        let theirs = session(pin: "bb22")
        _ = try offer(await pairings.start(Self.start, clientID: 2, identity: identity, store: store))
        pairings.cancelAll(clientID: 1)
        #expect(await mine.cancels.next() != nil)
        #expect(pairings.count == 1)
        #expect(theirs.cancels.buffered.isEmpty)
    }

    @Test func saveFailureAfterTheServerConfirmedIsStoreUnwritable() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        try store.save(PairedDevice(pin: KeyPin(hex: "bb22"), name: "other", pairedAt: Self.now), address: nil)
        chmod(folder.belfryFolder.path, 0o500)
        defer { chmod(folder.belfryFolder.path, 0o700) }
        session.answer(.success(PairedDevice(pin: KeyPin(hex: "aa11"), name: "mini", pairedAt: Self.now)))
        let result = await pairings.confirm(handle: offer.handle, shortName: "gordon", clientID: 1, store: store)
        guard case .failure(.storeUnwritable) = result else {
            Issue.record("expected storeUnwritable, got \(result)")
            return
        }
        #expect(store.servers().map(\.pin) == ["bb22"])
    }

    @Test func expiredPairingsAreSweptOnTheNextStart() async throws {
        let store = try folder.store()
        let stale = session(pin: "aa11")
        _ = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        clock.now = Self.now.addingTimeInterval(120 + 15)
        let fresh = FakePairingSession(pin: "bb22", expiresAt: clock.now.addingTimeInterval(120))
        starter.enqueue(.success(fresh))
        _ = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        #expect(await stale.cancels.next() != nil)
        #expect(pairings.count == 1)
        #expect(fresh.cancels.buffered.isEmpty)
    }
}
