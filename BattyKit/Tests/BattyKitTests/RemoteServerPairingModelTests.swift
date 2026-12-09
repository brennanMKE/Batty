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
    static let offer = GatewayPairingOffer(handle: "h1", serverName: "Gordon", serverPin: "aa11", code: "123456",
                                           expiresAt: Date(timeIntervalSince1970: 120), alreadyPaired: false)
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

    /// Starts pairing and returns once the code shows (the expiry timer is
    /// set right after, so its registration is the signal).
    private func showCode(_ request: RemoteServerPairingRequest) async -> Task<RemoteServerPairingOutcome, Never> {
        let model = model
        let task = Task { await model.startPairing(request) }
        #expect(await clock.waitForSleepers(1))
        #expect(await calls.received.next() == .pairStart(GatewayPairStart(address: Self.address, deviceName: "Cameron")))
        return task
    }

    @Test func startShowsTheOfferAndASuggestedUniqueName() async {
        let task = await showCode(request())
        #expect(model.phase == .showingCode(Self.offer))
        #expect(model.shortName == "gordon-2")
        #expect(model.shortNameProblem == nil)
        model.cancel()
        #expect(await outcome(of: task) == .cancelled)
    }

    @Test func theTypedNameWinsAndARePairKeepsItsStoredName() async {
        var task = await showCode(request(shortName: "mini"))
        #expect(model.shortName == "mini")
        model.cancel()
        _ = await outcome(of: task)
        _ = await calls.received.next()
        task = await showCode(request(known: ["aa11": "joe"]))
        #expect(model.shortName == "joe")
        model.cancel()
        _ = await outcome(of: task)
    }

    @Test func codesMatchSendsConfirmAndPairedEndsThePairing() async {
        let confirm = calls.gate("pairConfirm")
        let task = await showCode(request())
        model.codesMatch()
        #expect(model.phase == .confirming(Self.offer))
        #expect(await calls.received.next() == .pairConfirm(handle: "h1", shortName: "gordon-2"))
        confirm.put(.success(.paired(Self.paired)))
        #expect(await outcome(of: task) == .paired)
        #expect(model.phase == .idle)
    }

    @Test func cancelSendsPairCancelWithTheHandle() async {
        let task = await showCode(request())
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

    @Test func expiryCancelsAndSaysTheWindowClosed() async {
        let task = await showCode(request())
        #expect(await clock.advance(by: .seconds(120)) == 1)
        #expect(await outcome(of: task) == .failed("The pairing window closed. Open pairing on the server again, then try again."))
        #expect(await calls.received.next() == .pairCancel(handle: "h1"))
    }

    @Test func expiryDoesNotCutOffConfirming() async {
        let confirm = calls.gate("pairConfirm")
        let task = await showCode(request())
        model.codesMatch()
        #expect(await clock.advance(by: .seconds(300)) == 0)
        #expect(model.phase == .confirming(Self.offer))
        _ = await calls.received.next()
        confirm.put(.success(.paired(Self.paired)))
        #expect(await outcome(of: task) == .paired)
    }

    @Test func rejectionShowsTheMappedMessage() async {
        calls.answer("pairConfirm", with: .failure(.belfry(.http(status: 409, message: "pairing was rejected on the server"))))
        let task = await showCode(request())
        model.codesMatch()
        #expect(await outcome(of: task) == .failed("Pairing with Gordon didn't finish: pairing was rejected on the server."))
    }

    @Test func aRefusedNameReturnsToTheCodeWithTheReason() async {
        let confirm = calls.gate("pairConfirm")
        let task = await showCode(request())
        model.codesMatch()
        _ = await calls.received.next()
        confirm.put(.failure(.nameTaken(name: "gordon-2")))
        // Back on the code step, the expiry timer is set again: the signal the reply was handled.
        #expect(await clock.waitForSleepers(1))
        #expect(model.phase == .showingCode(Self.offer))
        #expect(model.message == "Another server is already called gordon-2.")
        model.shortName = "mini"
        #expect(model.message == nil)
        model.cancel()
        #expect(await outcome(of: task) == .cancelled)
    }

    @Test func anInvalidOrTakenNameDisablesCodesMatch() async {
        let task = await showCode(request())
        model.shortName = "-bad"
        #expect(model.shortNameProblem == RemoteServersModel.invalidNameMessage)
        model.shortName = "gordon"
        #expect(model.shortNameProblem == "Another server is already called gordon.")
        model.codesMatch()
        #expect(model.phase == .showingCode(Self.offer))
        #expect(calls.received.buffered.isEmpty)
        model.cancel()
        _ = await outcome(of: task)
    }

    @Test func startFailuresSayWhatToDo() async {
        let cases: [(GatewayCallError, String)] = [
            (.transport(domain: NSURLErrorDomain, code: -1206, message: "certificate required"),
             "Couldn't start pairing with localhost:7632. Open pairing on the server first (for example, run belfry-beta pair there), then try again."),
            (.transport(domain: NSURLErrorDomain, code: -1004, message: "refused"),
             "Can't reach localhost:7632. Check the address, and that Belfry is running there."),
            (.pairing(.serverKeyMismatch), "The server at this address isn't the one that offered to pair. Nothing was paired."),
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
    }

    @Test func prodPortGivesNoBetaExample() {
        let prod = GatewayServerAddress(kind: .manual, host: "gordon.local", port: 7622)
        let message = RemoteServerPairingModel.startMessage(for: .transport(domain: NSURLErrorDomain, code: -1205, message: "x"), address: prod)
        #expect(message == "Couldn't start pairing with gordon.local:7622. Open pairing on the server first, then try again.")
    }
}
