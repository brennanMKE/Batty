// RemoteServerPairingModelTests.swift

@testable import BattyKit
import Foundation
import GatewayProtocol
import Testing

/// Records every call as it arrives; a gated kind answers only when the test
/// puts its reply. The model makes its calls from main-actor Tasks, so the
/// mailboxes' hang guards wait out a backlogged main queue.
nonisolated final class GatedGatewayCalls: GatewayCalling, @unchecked Sendable {
    let received = AsyncMailbox<GatewayCall>(progressGuard: .live)
    private let lock = NSLock()
    private var replies: [String: Result<GatewayReply, GatewayCallError>] = [:]
    private var gates: [String: AsyncMailbox<Result<GatewayReply, GatewayCallError>>] = [:]

    func answer(_ kind: String, with result: Result<GatewayReply, GatewayCallError>) {
        lock.withLock { replies[kind] = result }
    }

    func gate(_ kind: String) -> AsyncMailbox<Result<GatewayReply, GatewayCallError>> {
        let gate = AsyncMailbox<Result<GatewayReply, GatewayCallError>>(progressGuard: .live)
        lock.withLock { gates[kind] = gate }
        return gate
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        received.put(call)
        let (gate, reply) = lock.withLock { (gates[call.kind], replies[call.kind]) }
        if let gate {
            guard let result = await gate.next() else { throw .gatewayUnavailable(reason: "test gate never answered") }
            return try result.get()
        }
        return try (reply ?? .success(.done)).get()
    }
}

@MainActor
struct RemoteServerPairingModelTests {
    static let address = GatewayServerAddress(kind: .manual, host: "localhost", port: 7632)
    static let offer = GatewayPairingOffer(handle: "h1", serverName: "Gordon", serverPin: "aa11",
                                           expiresAt: Date(timeIntervalSince1970: 120), alreadyPaired: false, triesLeft: 3)
    static let paired = GatewayPairedServer(pin: "aa11", name: "Gordon", pairedAt: Date(timeIntervalSince1970: 0), lastConnectedAt: nil,
                                            addresses: [address], lastWorkingAddress: nil, shortName: "gordon-2")

    let calls = GatedGatewayCalls()
    let clock = TestClock()
    let model: RemoteServerPairingModel

    init() {
        model = RemoteServerPairingModel(calls: calls, clock: clock)
        calls.answer("pairStart", with: .success(.pairing(Self.offer)))
    }

    private func request(shortName: String? = nil, known: [String: String] = ["bb22": "gordon"]) -> RemoteServerPairingRequest {
        RemoteServerPairingRequest(shortName: shortName, address: Self.address, deviceName: "Cameron", knownNames: known)
    }

    /// The pairing's outcome, or `nil` if it never finishes. Bounded by a
    /// main-queue progress guard, since every step of a pairing runs on
    /// the main actor and waits behind the rest of a full run.
    private func outcome(of task: Task<RemoteServerPairingOutcome, Never>) async -> RemoteServerPairingOutcome? {
        await awaitMainQueueBoundedValue { await task.value }
    }

    /// Starts pairing and returns once the PIN is asked for (the expiry timer
    /// is set right after, so its registration is the signal).
    private func enterPIN(_ request: RemoteServerPairingRequest) async -> Task<RemoteServerPairingOutcome, Never> {
        let model = model
        let task = Task { await model.startPairing(request) }
        #expect(await clock.waitForSleepers(1))
        #expect(await calls.received.next() == .pairStart(GatewayPairStart(address: Self.address, deviceName: "Cameron")))
        return task
    }

    @Test func startAsksForThePINWithASuggestedUniqueName() async {
        let task = await enterPIN(request())
        #expect(model.phase == .enteringPIN(Self.offer))
        #expect(model.shortName == "gordon-2")
        #expect(model.shortNameProblem == nil)
        model.cancel()
        #expect(await outcome(of: task) == .cancelled)
    }

    @Test func theTypedNameWinsAndARePairKeepsItsStoredName() async {
        var task = await enterPIN(request(shortName: "mini"))
        #expect(model.shortName == "mini")
        model.cancel()
        _ = await outcome(of: task)
        _ = await calls.received.next()
        task = await enterPIN(request(known: ["aa11": "joe"]))
        #expect(model.shortName == "joe")
        model.cancel()
        _ = await outcome(of: task)
    }

    @Test func cancelSendsPairCancelWithTheHandle() async {
        let task = await enterPIN(request())
        model.cancel()
        #expect(await outcome(of: task) == .cancelled)
        #expect(model.phase == .idle)
        #expect(await calls.received.next() == .pairCancel(handle: "h1"))
    }

    @Test func cancelWithNothingPairingSendsNothing() {
        model.cancel()
        #expect(model.phase == .idle)
        #expect(calls.received.buffered.isEmpty)
    }

    @Test func cancelWhileStartingCancelsTheOfferWhenItArrives() async {
        let start = calls.gate("pairStart")
        let model = model
        let task = Task { await model.startPairing(request()) }
        #expect(await calls.received.next() == .pairStart(GatewayPairStart(address: Self.address, deviceName: "Cameron")))
        #expect(model.phase == .starting)
        model.cancel()
        start.put(.success(.pairing(Self.offer)))
        #expect(await outcome(of: task) == .cancelled)
        #expect(await calls.received.next() == .pairCancel(handle: "h1"))
        #expect(model.phase == .idle)
    }

    @Test func anInvalidOrTakenNameDisablesPair() async {
        let task = await enterPIN(request())
        model.shortName = "-bad"
        #expect(model.shortNameProblem == RemoteServersModel.invalidNameMessage)
        model.shortName = "gordon"
        #expect(model.shortNameProblem == "Another server is already called gordon.")
        model.pin = "1234"
        model.submitPIN()
        #expect(model.phase == .enteringPIN(Self.offer))
        #expect(calls.received.buffered.isEmpty)
        model.cancel()
        _ = await outcome(of: task)
    }

    @Test func startFailuresSayWhatToDo() async {
        let unreachable = "Can't reach localhost:7632. Check the address, and that Belfry is running there."
        let certificate = "Batty couldn't make a secure connection to localhost:7632: there's a problem with its certificate."
        let notOpen = "Pairing isn't open on localhost:7632. Run belfry pair --instance beta there, then try again."
        let cases: [(GatewayCallError, String)] = [
            (.transport(domain: NSURLErrorDomain, code: -1004, message: "refused"), unreachable),
            (.transport(domain: NSURLErrorDomain, code: -1202, message: "untrusted"), certificate),
            (.transport(domain: NSURLErrorDomain, code: -1200, message: "secure connection failed"), certificate),
            (.transport(domain: NSOSStatusErrorDomain, code: -9807, message: "invalid chain"), certificate),
            (.pairing(.notOpen), notOpen),
            (.transport(domain: NSURLErrorDomain, code: -1011, message: "bad server response"),
             "Batty couldn't connect to localhost:7632: bad server response."),
            (.pairing(.serverTooOld), "This server is too old to pair; update Belfry."),
            (.pairing(.serverKeyMismatch), "The server at this address isn't the one that offered to pair, so something between this Mac and the server may be intercepting the connection. Nothing was paired."),
            (.belfry(.http(status: 429, message: "too many pairing attempts; open pairing again on the server")),
             "Too many pairing attempts. Open pairing again on localhost:7632."),
        ]
        for (error, message) in cases {
            calls.answer("pairStart", with: .failure(error))
            let model = model
            let pairingRequest = request()
            #expect(await awaitMainQueueBoundedValue { await model.startPairing(pairingRequest) } == .failed(message))
            #expect(model.phase == .idle)
        }
        #expect(Set([unreachable, certificate, notOpen]).count == 3)
        #expect(cases.map(\.1).filter { $0.contains("isn't open") } == [notOpen])
    }

    @Test func prodPortGivesNoBetaExample() {
        let prod = GatewayServerAddress(kind: .manual, host: "gordon.local", port: 7622)
        let message = RemoteServerPairingModel.startMessage(for: .pairing(.notOpen), address: prod)
        #expect(message == "Pairing isn't open on gordon.local:7622. Run belfry pair there, or choose Pair a Device… in Belfry's menu, then try again.")
        #expect(!message.contains("--instance beta"))
    }

    @Test func prodPortCertificateFailureIsNotNotOpen() {
        let prod = GatewayServerAddress(kind: .manual, host: "gordon.local", port: 7622)
        let message = RemoteServerPairingModel.startMessage(for: .transport(domain: NSURLErrorDomain, code: -1205, message: "x"), address: prod)
        #expect(message == "Batty couldn't make a secure connection to gordon.local:7622: there's a problem with its certificate.")
    }

    // MARK: - PIN pairing

    /// Returns once the model's phase is `expected`: each change of `phase`
    /// is the signal to look again, bounded by the main-queue progress guard.
    private func phase(_ expected: RemoteServerPairingModel.Phase) async -> Bool {
        let model = model
        return await awaitMainQueueBoundedValue { @MainActor in
            while model.phase != expected {
                await withCheckedContinuation { (changed: CheckedContinuation<Void, Never>) in
                    withObservationTracking { _ = model.phase } onChange: { changed.resume() }
                }
            }
            return true
        } ?? false
    }

    private func typePIN(_ pin: String) {
        model.pin = pin
    }

    @Test func pinFieldKeepsOnlyFourDigits() async {
        let task = await enterPIN(request())
        typePIN("1a2b")
        #expect(model.pin == "12")
        typePIN("123456")
        #expect(model.pin == "1234")
        typePIN("١٢")
        #expect(model.pin == "")
        model.cancel()
        _ = await outcome(of: task)
    }

    @Test func pairNeedsFourDigitsAndAValidName() async {
        let task = await enterPIN(request())
        typePIN("123")
        model.submitPIN()
        #expect(model.phase == .enteringPIN(Self.offer))
        typePIN("1234")
        model.shortName = "gordon"
        model.submitPIN()
        #expect(model.phase == .enteringPIN(Self.offer))
        #expect(calls.received.buffered.isEmpty)
        model.cancel()
        _ = await outcome(of: task)
    }

    @Test func rightPINEndsPaired() async {
        let submit = calls.gate("pairSubmitPIN")
        let task = await enterPIN(request())
        typePIN("0420")
        model.submitPIN()
        #expect(model.phase == .submittingPIN(Self.offer))
        typePIN("9999")
        #expect(model.pin == "0420")
        #expect(await calls.received.next() == .pairSubmitPIN(handle: "h1", pin: "0420", shortName: "gordon-2"))
        submit.put(.success(.paired(Self.paired)))
        #expect(await outcome(of: task) == .paired)
        #expect(model.phase == .idle)
        #expect(model.pin == "")
    }

    private func submitAndAnswer(_ result: Result<GatewayReply, GatewayCallError>, pin: String = "1111") async {
        let submit = calls.gate("pairSubmitPIN")
        typePIN(pin)
        model.submitPIN()
        _ = await calls.received.next()
        submit.put(result)
    }

    @Test func wrongPINClearsTheFieldAndSaysTriesLeft() async {
        let task = await enterPIN(request())
        await submitAndAnswer(.failure(.pairing(.wrongPIN(triesLeft: 2))))
        // Back on the PIN step, the expiry timer is set again: the signal the reply was handled.
        #expect(await clock.waitForSleepers(1))
        #expect(model.phase == .enteringPIN(Self.offer))
        #expect(model.pin == "")
        #expect(model.message == "That PIN didn't match. 2 tries left.")
        typePIN("4")
        #expect(model.message == nil)
        model.cancel()
        _ = await outcome(of: task)
    }

    @Test func oneTryLeftIsSingular() async {
        let task = await enterPIN(request())
        await submitAndAnswer(.failure(.pairing(.wrongPIN(triesLeft: 1))))
        #expect(await clock.waitForSleepers(1))
        #expect(model.message == "That PIN didn't match. 1 try left.")
        model.cancel()
        _ = await outcome(of: task)
    }

    @Test func newPINSaysANewPINIsShowing() async {
        let task = await enterPIN(request())
        await submitAndAnswer(.failure(.pairing(.newPIN)))
        #expect(await clock.waitForSleepers(1))
        #expect(model.phase == .enteringPIN(Self.offer))
        #expect(model.pin == "")
        #expect(model.message == "Too many tries. A new PIN is showing on Gordon.")
        model.cancel()
        _ = await outcome(of: task)
    }

    @Test func aRefusedNameReturnsToPINEntryKeepingThePIN() async {
        let task = await enterPIN(request())
        await submitAndAnswer(.failure(.nameTaken(name: "gordon-2")), pin: "0420")
        #expect(await clock.waitForSleepers(1))
        #expect(model.phase == .enteringPIN(Self.offer))
        #expect(model.pin == "0420")
        #expect(model.message == "Another server is already called gordon-2.")
        model.cancel()
        _ = await outcome(of: task)
    }

    @Test func windowClosedEndsWithTryAgain() async {
        let task = await enterPIN(request())
        await submitAndAnswer(.failure(.pairing(.windowClosed)))
        let message = "Pairing timed out. Open pairing on the server and try again."
        #expect(await phase(.pinEnded(Self.offer, message: message)))
        model.cancel()
        #expect(await outcome(of: task) == .cancelled)
        #expect(calls.received.buffered.isEmpty)
    }

    @Test func expiryDuringPINEntryEndsWithTryAgain() async {
        let task = await enterPIN(request())
        #expect(await clock.advance(by: .seconds(120)) == 1)
        #expect(await calls.received.next() == .pairCancel(handle: "h1"))
        #expect(model.phase == .pinEnded(Self.offer, message: "Pairing timed out. Open pairing on the server and try again."))
        model.cancel()
        #expect(await outcome(of: task) == .cancelled)
    }

    @Test func tryAgainStartsANewPairingOnTheSameSheet() async {
        let task = await enterPIN(request())
        model.shortName = "mini"
        #expect(await clock.advance(by: .seconds(120)) == 1)
        _ = await calls.received.next()
        let fresh = GatewayPairingOffer(handle: "h3", serverName: "Gordon", serverPin: "aa11",
                                        expiresAt: Date(timeIntervalSince1970: 300), alreadyPaired: false, triesLeft: 3)
        calls.answer("pairStart", with: .success(.pairing(fresh)))
        model.tryAgain()
        #expect(model.phase == .starting)
        #expect(await calls.received.next() == .pairStart(GatewayPairStart(address: Self.address, deviceName: "Cameron")))
        #expect(await clock.waitForSleepers(1))
        #expect(model.phase == .enteringPIN(fresh))
        #expect(model.shortName == "mini")
        let submit = calls.gate("pairSubmitPIN")
        typePIN("0420")
        model.submitPIN()
        #expect(await calls.received.next() == .pairSubmitPIN(handle: "h3", pin: "0420", shortName: "mini"))
        submit.put(.success(.paired(Self.paired)))
        #expect(await outcome(of: task) == .paired)
    }

    @Test func cancelDuringPINEntrySendsPairCancel() async {
        let task = await enterPIN(request())
        typePIN("12")
        model.cancel()
        #expect(await outcome(of: task) == .cancelled)
        #expect(await calls.received.next() == .pairCancel(handle: "h1"))
        #expect(model.phase == .idle)
        #expect(model.pin == "")
    }

    @Test func submitResultAfterCancelIsIgnored() async {
        let submit = calls.gate("pairSubmitPIN")
        let task = await enterPIN(request())
        typePIN("0420")
        model.submitPIN()
        _ = await calls.received.next()
        model.cancel()
        #expect(await outcome(of: task) == .cancelled)
        #expect(await calls.received.next() == .pairCancel(handle: "h1"))
        submit.put(.failure(.pairing(.wrongPIN(triesLeft: 2))))
        // Whenever the stale reply lands, it finds the pairing gone and changes nothing.
        let model = model
        _ = await awaitMainQueueBoundedValue { @MainActor in model.phase }
        #expect(model.phase == .idle)
        #expect(model.message == nil)
    }
}
