// GatewayPairingsTests.swift

@testable import BattyGatewayCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A PIN pairing whose `submit` answers only when the test says so.
nonisolated final class FakePINPairingSession: GatewayPINPairingSession, @unchecked Sendable {
    let serverName: String
    let serverPin: KeyPin
    let expiresAt: Date
    let triesLeft = 3
    let pinsLeft: Int? = nil
    let submits = AsyncMailbox<String>()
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

    func submit(pin: String) async throws -> PairedDevice {
        submits.put(pin)
        guard let result = await answers.next() else { throw CancellationError() }
        return try result.get()
    }

    func cancel() async {
        cancels.put(())
    }
}

nonisolated final class FakePINPairingStarter: @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [Result<FakePINPairingSession, any Error>] = []
    private(set) var deviceNames: [String] = []

    func enqueue(_ result: Result<FakePINPairingSession, any Error>) {
        lock.withLock { queued.append(result) }
    }

    var starter: BelfryPINPairingStarter {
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

nonisolated struct GatewayPairingsTests {
    static let now = Date(timeIntervalSince1970: 1_850_000_000)
    static let address = GatewayServerAddress(kind: .manual, host: "gordon.tail1234.ts.net", port: 7632)
    static let start = GatewayPairStart(address: address, deviceName: "Cameron")

    let folder = PairedServerFolder()
    let starter = FakePINPairingStarter()
    let clock = NowBox(GatewayPairingsTests.now)
    let identity: DeviceIdentity
    let pairings: GatewayPairings

    init() throws {
        identity = try DeviceIdentity.ephemeral(name: "gateway")
        let clock = clock
        pairings = GatewayPairings(startPairing: starter.starter, now: { clock.now })
    }

    private func session(pin: String = "aa11") -> FakePINPairingSession {
        let session = FakePINPairingSession(pin: pin, expiresAt: Self.now.addingTimeInterval(120))
        starter.enqueue(.success(session))
        return session
    }

    private func device(_ pin: String = "aa11") -> PairedDevice {
        PairedDevice(pin: KeyPin(hex: pin), name: "Gordon's Mac mini", pairedAt: Self.now)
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

    @Test func deviceNameOutsideOneTo64IsRefusedWithoutContactingTheServer() async throws {
        let store = try folder.store()
        let blank = GatewayPairStart(address: Self.address, deviceName: "   ")
        #expect(await pairings.start(blank, clientID: 1, identity: identity, store: store) == .failure(.other("This Mac's name must be 1 to 64 characters.")))
        let long = GatewayPairStart(address: Self.address, deviceName: String(repeating: "m", count: 65))
        #expect(await pairings.start(long, clientID: 1, identity: identity, store: store) == .failure(.other("This Mac's name must be 1 to 64 characters.")))
        #expect(starter.deviceNames.isEmpty)
    }

    @Test func unsafeCharactersInDeviceNameAreReplacedBeforeSending() async throws {
        let store = try folder.store()
        _ = session()
        _ = try offer(await pairings.start(GatewayPairStart(address: Self.address, deviceName: "Cam\u{202E}eron\tMac"), clientID: 1, identity: identity, store: store))
        _ = session(pin: "bb22")
        _ = try offer(await pairings.start(GatewayPairStart(address: Self.address, deviceName: "Studio\u{200B}Mac\u{200F}"), clientID: 2, identity: identity, store: store))
        #expect(starter.deviceNames == ["Cam eron Mac", "Studio Mac"])
    }

    @Test func zeroWidthJoinerInDeviceNameIsKept() async throws {
        let store = try folder.store()
        _ = session()
        _ = try offer(await pairings.start(GatewayPairStart(address: Self.address, deviceName: "👨\u{200D}👩\u{200D}👧 Mac"), clientID: 1, identity: identity, store: store))
        _ = session(pin: "bb22")
        _ = try offer(await pairings.start(GatewayPairStart(address: Self.address, deviceName: "a\u{200C}b"), clientID: 2, identity: identity, store: store))
        #expect(starter.deviceNames == ["👨\u{200D}👩\u{200D}👧 Mac", "a\u{200C}b"])
    }

    @Test func deviceNameOfOnlyUnsafeCharactersIsRefusedWithoutContactingTheServer() async throws {
        let store = try folder.store()
        let start = GatewayPairStart(address: Self.address, deviceName: "\u{202E}\u{200B}\t")
        #expect(await pairings.start(start, clientID: 1, identity: identity, store: store) == .failure(.other("This Mac's name must be 1 to 64 characters.")))
        #expect(starter.deviceNames.isEmpty)
    }

    @Test func belfryErrorsFromStartMap() async throws {
        let store = try folder.store()
        starter.enqueue(.failure(BelfryClientError.http(status: 500, message: "boom")))
        #expect(await pairings.start(Self.start, clientID: 1, identity: identity, store: store) == .failure(.belfry(.http(status: 500, message: "boom"))))
    }

    @Test func aURLErrorFromStartIsTransportNotNotOpen() async throws {
        let store = try folder.store()
        for code in [URLError.Code.secureConnectionFailed, .serverCertificateUntrusted, .cannotConnectToHost] {
            starter.enqueue(.failure(URLError(code)))
            let result = await pairings.start(Self.start, clientID: 1, identity: identity, store: store)
            guard case .failure(.transport(let domain, let reported, _)) = result else {
                Issue.record("\(code.rawValue) gave \(result), not a transport failure")
                continue
            }
            #expect(domain == NSURLErrorDomain)
            #expect(reported == code.rawValue)
            #expect(result != .failure(.pairing(.notOpen)))
        }
    }

    @Test func invalidShortNameIsRefusedBeforeThePINIsSent() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        #expect(await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: "Gor don", clientID: 1, store: store) == .failure(.invalidName(name: "Gor don")))
        #expect(pairings.count == 1)
        #expect(session.submits.buffered.isEmpty)
    }

    @Test func unknownOrOtherClientsHandleIsRefused() async throws {
        let store = try folder.store()
        _ = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        let refused = GatewayResult.failure(.other("That pairing is no longer in progress."))
        #expect(await pairings.submitPIN(handle: "nope", pin: "0420", shortName: "gordon", clientID: 1, store: store) == refused)
        #expect(await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: "gordon", clientID: 2, store: store) == refused)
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

    @Test func saveFailureAfterTheServerAcceptedIsStoreUnwritable() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        try store.save(PairedDevice(pin: KeyPin(hex: "bb22"), name: "other", pairedAt: Self.now), address: Self.address)
        chmod(folder.clientFolder.path, 0o500)
        defer { chmod(folder.clientFolder.path, 0o700) }
        session.answer(.success(device()))
        let result = await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: "gordon", clientID: 1, store: store)
        guard case .failure(.storeUnwritable) = result else {
            Issue.record("expected storeUnwritable, got \(result)")
            return
        }
        #expect(store.servers().map(\.pin) == ["bb22"])
    }

    @Test func startOffersThePINPairingAndItsTriesLeft() async throws {
        let store = try folder.store()
        _ = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        #expect(offer.triesLeft == 3)
        #expect(offer.serverPin == "aa11")
        #expect(offer.serverName == "Gordon's Mac mini")
        #expect(!offer.alreadyPaired)
        #expect(starter.deviceNames == ["Cameron"])
    }

    @Test func pinStartFailuresMap() async throws {
        let store = try folder.store()
        let cases: [(GatewayPINPairingFailure, GatewayPairingError)] = [
            (.notOpen, .notOpen), (.busy, .busy), (.rateLimited, .rateLimited), (.expired, .windowClosed), (.notOffered, .serverTooOld),
        ]
        for (failure, expected) in cases {
            starter.enqueue(.failure(failure))
            #expect(await pairings.start(Self.start, clientID: 1, identity: identity, store: store) == .failure(.pairing(expected)))
        }
        #expect(pairings.count == 0)
    }

    @Test func startWithoutATokenOnABoundServerIsBoundToAccount() async throws {
        let store = try folder.store()
        starter.enqueue(.failure(GatewayPINPairingFailure.http(status: 401, reason: "unauthorized")))
        #expect(await pairings.start(Self.start, clientID: 1, identity: identity, store: store) == .failure(.pairing(.boundToAccount)))
    }

    /// A 401 that names a token error isn't the missing-token refusal.
    @Test func startRefusedForAnotherAuthReasonIsNotBoundToAccount() async throws {
        let store = try folder.store()
        starter.enqueue(.failure(GatewayPINPairingFailure.http(status: 401, reason: "invalid_token")))
        #expect(await pairings.start(Self.start, clientID: 1, identity: identity, store: store)
                == .failure(.belfry(.http(status: 401, message: "invalid_token"))))
    }

    @Test func submitPINSavesTheServerWithItsAddressAndShortName() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        session.answer(.success(device()))
        let result = await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: "gordon", clientID: 1, store: store)
        guard case .success(.paired(let server)) = result else {
            Issue.record("expected paired, got \(result)")
            return
        }
        #expect(await session.submits.next() == "0420")
        #expect(server.pin == "aa11")
        #expect(server.shortName == "gordon")
        #expect(server.addresses == [Self.address])
        #expect(pairings.count == 0)
    }

    @Test func malformedPINIsRefusedWithoutContactingTheServer() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        for pin in ["", "123", "12345", "12a4", "١٢٣٤"] {
            #expect(await pairings.submitPIN(handle: offer.handle, pin: pin, shortName: "gordon", clientID: 1, store: store)
                == .failure(.other("Enter the 4-digit PIN.")))
        }
        #expect(session.submits.buffered.isEmpty)
        #expect(pairings.count == 1)
    }

    @Test func wrongPINKeepsThePairingOpenForAnotherTry() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        session.answer(.failure(GatewayPINPairingFailure.wrongPIN(triesLeft: 2)))
        #expect(await pairings.submitPIN(handle: offer.handle, pin: "1111", shortName: "gordon", clientID: 1, store: store)
            == .failure(.pairing(.wrongPIN(triesLeft: 2))))
        #expect(pairings.count == 1)
        #expect(session.cancels.buffered.isEmpty)
        session.answer(.success(device()))
        guard case .success(.paired) = await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: "gordon", clientID: 1, store: store) else {
            Issue.record("expected the second submit to pair")
            return
        }
        #expect(session.submits.buffered == ["1111", "0420"])
    }

    @Test func newPINKeepsThePairingOpen() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        session.answer(.failure(GatewayPINPairingFailure.newPIN))
        #expect(await pairings.submitPIN(handle: offer.handle, pin: "1111", shortName: nil, clientID: 1, store: store) == .failure(.pairing(.newPIN)))
        #expect(pairings.count == 1)
        session.answer(.success(device()))
        guard case .success(.paired) = await pairings.submitPIN(handle: offer.handle, pin: "2222", shortName: nil, clientID: 1, store: store) else {
            Issue.record("expected the new PIN to pair")
            return
        }
    }

    @Test func expiredOrBusyDropsThePairing() async throws {
        let store = try folder.store()
        for (failure, expected) in [(GatewayPINPairingFailure.expired, GatewayPairingError.windowClosed), (.busy, .busy)] {
            let session = session()
            let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
            session.answer(.failure(failure))
            #expect(await pairings.submitPIN(handle: offer.handle, pin: "1111", shortName: nil, clientID: 1, store: store) == .failure(.pairing(expected)))
            #expect(pairings.count == 0)
            #expect(await session.cancels.next() != nil)
        }
        #expect(store.servers().isEmpty)
    }

    @Test func securityFailuresEndThePairingAndAreNotAWrongPIN() async throws {
        let store = try folder.store()
        let cases: [(GatewayPINPairingFailure, GatewayPairingError)] = [
            (.serverConfirmationFailed, .serverConfirmationFailed), (.serverKeyMismatch, .serverKeyMismatch),
        ]
        for (failure, expected) in cases {
            let session = session()
            let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
            session.answer(.failure(failure))
            #expect(await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: nil, clientID: 1, store: store) == .failure(.pairing(expected)))
            #expect(pairings.count == 0)
            #expect(await session.cancels.next() != nil)
        }
        #expect(store.servers().isEmpty)
    }

    @Test func secondSubmitWhileOneIsInFlightIsRefused() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        let pairings = pairings
        let first = Task { await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: nil, clientID: 1, store: store) }
        #expect(await session.submits.next() == "0420")
        #expect(await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: nil, clientID: 1, store: store)
            == .failure(.other("That pairing is no longer in progress.")))
        session.answer(.success(device()))
        guard case .success(.paired) = await first.value else {
            Issue.record("expected the first submit to pair")
            return
        }
        #expect(session.submits.buffered.isEmpty)
    }

    @Test func takenNameIsRefusedBeforeThePINIsSent() async throws {
        let store = try folder.store()
        try store.save(PairedDevice(pin: KeyPin(hex: "bb22"), name: "other", pairedAt: Self.now), address: Self.address, shortName: "gordon")
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        #expect(await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: "gordon", clientID: 1, store: store) == .failure(.nameTaken(name: "gordon")))
        #expect(pairings.count == 1)
        #expect(session.submits.buffered.isEmpty)
        session.answer(.success(device()))
        guard case .success(.paired) = await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: "mini", clientID: 1, store: store) else {
            Issue.record("expected another name to pair")
            return
        }
    }

    @Test func rePairingKeepsItsShortNameAfterSuccess() async throws {
        let store = try folder.store()
        try store.save(PairedDevice(pin: KeyPin(hex: "aa11"), name: "mini", pairedAt: Self.now), address: Self.address, shortName: "gordon")
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        #expect(offer.alreadyPaired)
        session.answer(.success(device()))
        guard case .success(.paired(let server)) = await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: "gordon", clientID: 1, store: store) else {
            Issue.record("expected paired")
            return
        }
        #expect(server.shortName == "gordon")
        #expect(store.servers().count == 1)
    }

    @Test func serverStoreFailedIsMapped() async throws {
        let store = try folder.store()
        let session = session()
        let offer = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        session.answer(.failure(GatewayPINPairingFailure.storeFailed))
        #expect(await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: nil, clientID: 1, store: store) == .failure(.pairing(.serverStoreFailed)))
        #expect(pairings.count == 0)
        #expect(store.servers().isEmpty)
    }

    @Test func pairingsAreSweptAfterTheWindow() async throws {
        let store = try folder.store()
        let stale = session(pin: "aa11")
        _ = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        clock.now = Self.now.addingTimeInterval(120 + 15)
        let fresh = FakePINPairingSession(pin: "bb22", expiresAt: clock.now.addingTimeInterval(120))
        starter.enqueue(.success(fresh))
        _ = try offer(await pairings.start(Self.start, clientID: 1, identity: identity, store: store))
        #expect(await stale.cancels.next() != nil)
        #expect(pairings.count == 1)
        #expect(fresh.cancels.buffered.isEmpty)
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

    @Test func pinPairingFailuresMapToGatewayPairingErrors() {
        let cases: [(GatewayPINPairingFailure, GatewayCallError)] = [
            (.wrongPIN(triesLeft: 1), .pairing(.wrongPIN(triesLeft: 1))),
            (.newPIN, .pairing(.newPIN)),
            (.expired, .pairing(.windowClosed)),
            (.notOpen, .pairing(.notOpen)),
            (.busy, .pairing(.busy)),
            (.rateLimited, .pairing(.rateLimited)),
            (.storeFailed, .pairing(.serverStoreFailed)),
            (.serverConfirmationFailed, .pairing(.serverConfirmationFailed)),
            (.serverKeyMismatch, .pairing(.serverKeyMismatch)),
            (.notOffered, .pairing(.serverTooOld)),
            (.http(status: 418, reason: "teapot"), .belfry(.http(status: 418, message: "teapot"))),
        ]
        for (failure, expected) in cases {
            let error: any Error = failure
            #expect(GatewayCallError(error) == expected)
        }
    }
}

nonisolated struct GatewayPINPairingErrorMappingTests {
    @Test func everyBelfryPINPairingErrorMaps() {
        let cases: [(BelfryPINPairingError, GatewayPINPairingFailure, GatewayCallError)] = [
            (.wrongPIN(triesLeft: 2), .wrongPIN(triesLeft: 2), .pairing(.wrongPIN(triesLeft: 2))),
            (.newPIN, .newPIN, .pairing(.newPIN)),
            (.expired, .expired, .pairing(.windowClosed)),
            (.notOpen, .notOpen, .pairing(.notOpen)),
            (.busy, .busy, .pairing(.busy)),
            (.notOffered, .notOffered, .pairing(.serverTooOld)),
            (.rateLimited, .rateLimited, .pairing(.rateLimited)),
            (.storeFailed, .storeFailed, .pairing(.serverStoreFailed)),
            (.serverConfirmationFailed, .serverConfirmationFailed, .pairing(.serverConfirmationFailed)),
            (.serverKeyMismatch, .serverKeyMismatch, .pairing(.serverKeyMismatch)),
            (.http(status: 400, reason: "invalidPIN"), .http(status: 400, reason: "invalidPIN"),
             .belfry(.http(status: 400, message: "invalidPIN"))),
        ]
        for (belfry, failure, call) in cases {
            #expect(GatewayPINPairingFailure(belfry) == failure)
            #expect(GatewayCallError(GatewayPINPairingFailure(belfry) as any Error) == call)
        }
    }

    /// Belfry passes network failures through untyped; they map like any other call's.
    @Test func aURLErrorIsATransportError() {
        let error: any Error = URLError(.cannotConnectToHost)
        guard case .transport(let domain, let code, _) = GatewayCallError(error) else {
            Issue.record("expected a transport error")
            return
        }
        #expect(domain == NSURLErrorDomain)
        #expect(code == URLError.Code.cannotConnectToHost.rawValue)
    }
}
