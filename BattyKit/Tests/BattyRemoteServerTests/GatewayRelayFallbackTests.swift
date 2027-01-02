// GatewayRelayFallbackTests.swift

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

/// One fake server per address, so a test can make some addresses unreachable.
nonisolated final class AddressedServers: @unchecked Sendable {
    private let lock = NSLock()
    private var servers: [String: FakeBelfryServer] = [:]
    private var tried: [String] = []

    /// Hosts in the order clients were made for them.
    var attempts: [String] { lock.withLock { tried } }

    func server(_ host: String) -> FakeBelfryServer {
        lock.withLock {
            if let server = servers[host] { return server }
            let server = FakeBelfryServer()
            servers[host] = server
            return server
        }
    }

    var factory: BelfryClientFactory {
        { baseURL, _, _, _ in
            let host = baseURL.host() ?? ""
            self.lock.withLock { self.tried.append(host) }
            return self.server(host)
        }
    }
}

nonisolated extension GatewayRelayTests {
    static let pin = KeyPin(hex: "aa11")
    static let lan = GatewayServerAddress(kind: .manual, host: "192.168.1.5", port: 7632)
    static let tail = GatewayServerAddress(kind: .tailnet, host: "gordon.ts.net", port: 7632)
    static let bonjour = GatewayServerAddress(kind: .bonjour, host: "gordon.local", port: 7632, serviceName: "gordon")
    static let refused = URLError(.cannotConnectToHost)

    /// `answered` answered just now, so a call that is sent once goes there without a search.
    fileprivate func makeRelay(_ folder: PairedServerFolder, _ servers: AddressedServers, addresses: [GatewayServerAddress],
                       live: [GatewayServerAddress] = [], answered: GatewayServerAddress? = nil, clock: TestClock = TestClock()) throws -> GatewayRelay {
        let store = try folder.store()
        for address in addresses {
            try store.save(PairedDevice(pin: Self.pin, name: "gordon", pairedAt: Date(timeIntervalSince1970: 1_800_000_000)), address: address)
        }
        let reachability = GatewayReachability(clock: clock)
        if let answered { reachability.answered(answered, pin: Self.pin) }
        return GatewayRelay(identity: try DeviceIdentity.ephemeral(name: "gateway"), store: store, makeClient: servers.factory,
                            reachability: reachability, now: { RelayHarness.now }, liveAddresses: { _ in live })
    }

    @Test func transportFailureFallsBackToNextAddressAndRecordsLastWorking() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail])
        servers.server(Self.lan.host).fail(with: Self.refused)
        let result = await relay.perform(.info(GatewayServerTarget(pin: Self.pin.hex)))
        #expect(result == .success(.info(servers.server(Self.tail.host).serverInfo)))
        #expect(servers.attempts == [Self.lan.host, Self.tail.host])
        #expect(relay.store.server(pinHex: Self.pin.hex)?.lastWorkingAddress == Self.tail)
    }

    private static let gordonLocal = GatewayServerAddress(kind: .bonjour, host: "gordon.local", port: 7622, serviceName: "gordon")

    private func tailnetDiscovery(_ statuses: String...) -> GatewayDiscovery {
        let discovery = GatewayDiscovery(pairedPins: { [] })
        let server = GatewayPairedServer(pin: Self.pin.hex, name: "gordon", pairedAt: Date(timeIntervalSince1970: 1_800_000_000), lastConnectedAt: nil,
                                         addresses: [Self.gordonLocal], lastWorkingAddress: nil)
        for json in statuses {
            discovery.learnTailnet(statusJSON: Data(json.utf8), servers: [server])
        }
        return discovery
    }

    private func makeRelay(_ folder: PairedServerFolder, _ servers: AddressedServers, discovery: GatewayDiscovery) throws -> GatewayRelay {
        let store = try folder.store()
        try store.save(PairedDevice(pin: Self.pin, name: "gordon", pairedAt: Date(timeIntervalSince1970: 1_800_000_000)), address: Self.gordonLocal)
        return GatewayRelay(identity: try DeviceIdentity.ephemeral(name: "gateway"), store: store, makeClient: servers.factory,
                            reachability: GatewayReachability(clock: TestClock()), now: { RelayHarness.now }, liveAddresses: { discovery.liveAddresses(pin: $0) })
    }

    @Test func bonjourOnlyPinFallsBackToLearnedTailnetAndRecordsIt() async throws {
        let tailnet = GatewayServerAddress(kind: .tailnet, host: "gordon.tailnet.ts.net", port: 7622)
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, discovery: tailnetDiscovery(TailscaleFixtures.withPeers))
        servers.server(Self.gordonLocal.host).fail(with: URLError(.cannotFindHost))
        let result = await relay.perform(.info(GatewayServerTarget(pin: Self.pin.hex)))
        #expect(result == .success(.info(servers.server(tailnet.host).serverInfo)))
        #expect(servers.attempts == [Self.gordonLocal.host, tailnet.host])
        let stored = relay.store.server(pinHex: Self.pin.hex)
        #expect(stored?.lastWorkingAddress == tailnet)
        #expect(stored?.addresses.contains(tailnet) == true)

        let createFolder = PairedServerFolder()
        let createServers = AddressedServers()
        let createRelay = try makeRelay(createFolder, createServers, discovery: tailnetDiscovery(TailscaleFixtures.withPeers))
        createRelay.reachability.answered(Self.gordonLocal, pin: Self.pin)
        createServers.server(Self.gordonLocal.host).fail(with: URLError(.cannotFindHost))
        guard case .success = await createRelay.perform(.create(GatewayServerTarget(pin: Self.pin.hex), CreateTerminalRequest())) else {
            Issue.record("expected create to fall back to the tailnet address")
            return
        }
        #expect(createServers.attempts == [Self.gordonLocal.host, tailnet.host])
    }

    @Test func bonjourOnlyPinWithoutTailscaleStatusTriesOnlyTheLocalName() async throws {
        for discovery in [tailnetDiscovery(), tailnetDiscovery(TailscaleFixtures.withPeers, TailscaleFixtures.stopped)] {
            let folder = PairedServerFolder()
            let servers = AddressedServers()
            let relay = try makeRelay(folder, servers, discovery: discovery)
            servers.server(Self.gordonLocal.host).fail(with: URLError(.cannotFindHost))
            guard case .failure(.transport) = await relay.perform(.info(GatewayServerTarget(pin: Self.pin.hex))) else {
                Issue.record("expected a transport failure")
                continue
            }
            #expect(servers.attempts == [Self.gordonLocal.host])
        }
    }

    @Test func serverRefusalDoesNotFallBack() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail])
        servers.server(Self.lan.host).fail(with: BelfryClientError.http(status: 409, message: "not permitted"))
        let result = await relay.perform(.info(GatewayServerTarget(pin: Self.pin.hex)))
        #expect(result == .failure(.belfry(.http(status: 409, message: "not permitted"))))
        #expect(servers.attempts == [Self.lan.host])
        #expect(relay.store.server(pinHex: Self.pin.hex)?.lastWorkingAddress == nil)
    }

    @Test func lastWorkingIsTriedFirst() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail])
        try relay.store.recordSuccess(pin: Self.pin, address: Self.tail, at: RelayHarness.now)
        _ = await relay.perform(.device(GatewayServerTarget(pin: Self.pin.hex)))
        #expect(servers.attempts == [Self.tail.host])
    }

    @Test func liveBonjourAddressTriedAfterRecordedOnes() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], live: [Self.tail, Self.bonjour])
        servers.server(Self.lan.host).fail(with: Self.refused)
        servers.server(Self.tail.host).fail(with: Self.refused)
        let result = await relay.perform(.info(GatewayServerTarget(pin: Self.pin.hex)))
        #expect(result == .success(.info(servers.server(Self.bonjour.host).serverInfo)))
        #expect(servers.attempts == [Self.lan.host, Self.tail.host, Self.bonjour.host])
        let record = relay.store.server(pinHex: Self.pin.hex)
        #expect(record?.lastWorkingAddress == Self.bonjour)
        #expect(record?.addresses == [Self.lan, Self.tail, Self.bonjour])
    }

    @Test func everyAddressFailingReturnsTheLastTransportError() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail])
        servers.server(Self.lan.host).fail(with: Self.refused)
        servers.server(Self.tail.host).fail(with: URLError(.timedOut))
        guard case .failure(.transport(let domain, let code, _)) = await relay.perform(.info(GatewayServerTarget(pin: Self.pin.hex))) else {
            Issue.record("expected a transport failure")
            return
        }
        #expect(domain == NSURLErrorDomain)
        #expect(code == URLError.timedOut.rawValue)
        #expect(servers.attempts == [Self.lan.host, Self.tail.host])
    }

    /// Belfry's client cancels the TLS challenge of a server with another key.
    static let otherKey = URLError(.cancelled)

    /// Another device may have the old address: that says nothing about the server.
    @Test(arguments: [true, false])
    func oneAddressWithAnotherKeyAndOneSilentIsUnreachable(otherKeyFirst: Bool) async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail])
        servers.server(Self.lan.host).fail(with: otherKeyFirst ? Self.otherKey : URLError(.timedOut))
        servers.server(Self.tail.host).fail(with: otherKeyFirst ? URLError(.timedOut) : Self.otherKey)
        #expect(await relay.perform(.terminals(Self.target, labels: [:])) == .failure(GatewayCallError(URLError(.timedOut))))
        #expect(servers.attempts == [Self.lan.host, Self.tail.host])
    }

    @Test func everyAddressWithAnotherKeyIsAnIdentityError() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail])
        servers.server(Self.lan.host).fail(with: Self.otherKey)
        servers.server(Self.tail.host).fail(with: URLError(.clientCertificateRejected))
        #expect(await relay.perform(.terminals(Self.target, labels: [:])) == .failure(GatewayCallError(URLError(.clientCertificateRejected))))
    }

    /// What is sent to one address after the other, once the address that answered last doesn't.
    @Test(arguments: [true, false])
    func aChangeWithAnotherKeyAtOneAddressIsUnreachable(otherKeyFirst: Bool) async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], answered: Self.lan)
        servers.server(Self.lan.host).fail(with: otherKeyFirst ? Self.otherKey : URLError(.timedOut))
        servers.server(Self.tail.host).fail(with: otherKeyFirst ? URLError(.timedOut) : Self.otherKey)
        #expect(await relay.perform(.updateTags(Self.target, id: "t1", add: ["a"], remove: [])) == .failure(GatewayCallError(URLError(.timedOut))))
        #expect(servers.attempts == [Self.lan.host, Self.tail.host])
    }

    @Test func aCreateStillStopsAtALostConnection() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], live: [Self.bonjour], answered: Self.lan)
        servers.server(Self.lan.host).fail(with: Self.otherKey)
        servers.server(Self.tail.host).fail(with: URLError(.networkConnectionLost))
        #expect(await relay.perform(.create(Self.target, CreateTerminalRequest())) == .failure(GatewayCallError(URLError(.networkConnectionLost))))
        #expect(servers.attempts == [Self.lan.host, Self.tail.host])
    }

    // MARK: - A server that refuses this Mac's certificate (#1290)

    /// Only the server itself can refuse it, whatever happens at its other addresses.
    @Test(arguments: [true, false], [URLError(.timedOut), otherKey, URLError(.networkConnectionLost)])
    func aRefusalWinsOverAnotherError(refusedFirst: Bool, other: URLError) async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let clock = TestClock()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], clock: clock)
        servers.server(Self.lan.host).fail(with: refusedFirst ? Self.deviceRefusal : other)
        servers.server(Self.tail.host).fail(with: refusedFirst ? other : Self.deviceRefusal)
        async let read = relay.perform(.terminals(Self.target, labels: [:]))
        // The first address's head start, and the pause.
        try #require(await clock.waitForSleepers(2))
        await clock.advance(by: GatewayRelay.confirmPause)
        #expect(await read == .failure(.deviceRefused(Self.deviceRefusal)))
        async let found = relay.locate(Self.target)
        // And the bound.
        try #require(await clock.waitForSleepers(3))
        await clock.advance(by: GatewayRelay.confirmPause)
        guard case .failure(let error) = await found else {
            Issue.record("expected no address")
            return
        }
        #expect(error == .deviceRefused(Self.deviceRefusal))
    }

    @Test func anAddressThatAnswersWinsOverARefusal() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let clock = TestClock()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], clock: clock)
        servers.server(Self.lan.host).fail(with: Self.deviceRefusal)
        async let read = relay.perform(.device(Self.target))
        try #require(await clock.waitForSleepers(2))
        // It doesn't wait for the pause either.
        await clock.advance(by: GatewayRelay.headStart)
        #expect(await read == .success(.device(servers.server(Self.tail.host).deviceInfo)))
    }

    /// The create's connection dropped, and its answer with it: no second one at the next address.
    @Test func aRefusedCreateIsNotSentToTheNextAddress() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let clock = TestClock()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], answered: Self.lan, clock: clock)
        servers.server(Self.lan.host).fail(with: Self.deviceRefusal)
        async let created = relay.perform(.create(Self.target, CreateTerminalRequest()))
        try await clock.passConfirmPause()
        #expect(await created == .failure(.deviceRefused(Self.deviceRefusal)))
        #expect(servers.server(Self.tail.host).calls.isEmpty)
    }

    /// The question of a silent stream: only the server's own key gets as far as a refusal.
    @Test func aConfirmedRefusalIsAnAnswer() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let clock = TestClock()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan], clock: clock)
        let server = servers.server(Self.lan.host)
        for (second, isAnswer) in [(Self.deviceRefusal, true), (URLError(.timedOut), false)] as [(any Error, Bool)] {
            server.failNext(with: Self.deviceRefusal, second)
            async let answers = relay.answers(Self.target)
            // The bound, and the pause.
            try #require(await clock.waitForSleepers(2))
            await clock.advance(by: GatewayRelay.confirmPause)
            #expect(await answers == isAnswer)
        }
        server.failNext(with: Self.otherKey)
        #expect(await !relay.answers(Self.target))
    }

    /// An answer after `quickAnswer` proves nothing, so the other address isn't waited for.
    @Test func aConfirmedRefusalIsAQuickAnswerBesideASilentAddress() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let clock = TestClock()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], clock: clock)
        servers.server(Self.lan.host).fail(with: Self.deviceRefusal)
        servers.server(Self.tail.host).gate(Self.silence)
        let answered = AsyncMailbox<Bool>()
        let task = Task { answered.put(await relay.answers(Self.target)) }
        try #require(await clock.waitForSleepers(3))
        await clock.advance(by: GatewayRelay.confirmPause)
        #expect(await answered.next() == true)
        #expect(GatewayRelay.confirmPause < GatewayLiveness.quickAnswer)
        task.cancel()
    }

    @Test func explicitTargetAddressIsTheOnlyAttempt() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], live: [Self.bonjour])
        servers.server(Self.lan.host).fail(with: Self.refused)
        let result = await relay.perform(.info(GatewayServerTarget(pin: Self.pin.hex, address: Self.lan)))
        guard case .failure(.transport) = result else {
            Issue.record("expected a transport failure")
            return
        }
        #expect(servers.attempts == [Self.lan.host])
    }

    static var target: GatewayServerTarget { GatewayServerTarget(pin: pin.hex) }

    static let mutatingCalls: [GatewayCall] = [
        .create(target, CreateTerminalRequest()),
        .terminate(target, id: "t1"),
        .forget(target, id: "t1"),
    ] + GatewayRunCallTests.sentOnce

    @Test func createTimeoutDoesNotFallBack() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], answered: Self.lan)
        servers.server(Self.lan.host).fail(with: URLError(.timedOut))
        let result = await relay.perform(.create(Self.target, CreateTerminalRequest()))
        #expect(result == .failure(GatewayCallError(URLError(.timedOut))))
        #expect(servers.attempts == [Self.lan.host])
        #expect(servers.server(Self.tail.host).calls.isEmpty)
        #expect(relay.store.server(pinHex: Self.pin.hex)?.lastWorkingAddress == nil)
    }

    @Test(arguments: mutatingCalls, [
        URLError(.networkConnectionLost) as any Error,
        URLError(.timedOut),
        URLError(.badServerResponse),
        NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET)),
    ])
    func mutatingCallAfterLostConnectionDoesNotFallBack(call: GatewayCall, error: any Error) async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], live: [Self.bonjour], answered: Self.lan)
        servers.server(Self.lan.host).fail(with: error)
        let result = await relay.perform(call)
        #expect(result == .failure(GatewayCallError(error)))
        #expect(servers.attempts == [Self.lan.host])
    }

    @Test func createRefusedConnectionFallsBack() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], answered: Self.lan)
        servers.server(Self.lan.host).fail(with: Self.refused)
        let result = await relay.perform(.create(Self.target, CreateTerminalRequest()))
        guard case .success(.created(let terminal, _)) = result else {
            Issue.record("expected the terminal to be created at the tailnet address, got \(result)")
            return
        }
        #expect(terminal.id == "t1")
        #expect(servers.attempts == [Self.lan.host, Self.tail.host])
        #expect(relay.store.server(pinHex: Self.pin.hex)?.lastWorkingAddress == Self.tail)
    }

    @Test(arguments: mutatingCalls, [
        URLError(.cannotFindHost) as any Error,
        URLError(.dnsLookupFailed),
        URLError(.notConnectedToInternet),
        URLError(.secureConnectionFailed),
        URLError(.serverCertificateUntrusted),
        URLError(.cancelled),
        NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNREFUSED)),
        NSError(domain: NSPOSIXErrorDomain, code: Int(EHOSTUNREACH)),
        NSError(domain: NSPOSIXErrorDomain, code: Int(ENETUNREACH)),
    ])
    func mutatingCallFallsBackWhenNothingWasSent(call: GatewayCall, error: any Error) async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], answered: Self.lan)
        servers.server(Self.lan.host).fail(with: error)
        let result = await relay.perform(call)
        guard case .success = result else {
            Issue.record("expected success at the tailnet address, got \(result)")
            return
        }
        #expect(servers.attempts == [Self.lan.host, Self.tail.host])
    }

    @Test(arguments: [
        GatewayCall.info(target), .device(target), .terminals(target, labels: [:]), .output(target, id: "t1", lines: nil), .rawOutput(target, id: "t1", bytes: 1),
    ])
    func readOnlyCallTimeoutStillFallsBack(call: GatewayCall) async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail])
        servers.server(Self.lan.host).fail(with: URLError(.timedOut))
        let result = await relay.perform(call)
        guard case .success = result else {
            Issue.record("expected success at the tailnet address, got \(result)")
            return
        }
        #expect(servers.attempts == [Self.lan.host, Self.tail.host])
    }
}

/// A server whose first address gets no answer, as a home address does from elsewhere (#1121).
nonisolated extension GatewayRelayTests {
    private static let silence = FakeBelfryServer.silence

    private struct Silent {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let clock = TestClock()
        let relay: GatewayRelay
        var lan: FakeBelfryServer { servers.server(GatewayRelayTests.lan.host) }
        var tail: FakeBelfryServer { servers.server(GatewayRelayTests.tail.host) }
        var lastWorking: GatewayServerAddress? { relay.store.server(pinHex: GatewayRelayTests.pin.hex)?.lastWorkingAddress }

        init(answered: GatewayServerAddress? = nil) throws {
            relay = try GatewayRelayTests().makeRelay(folder, servers, addresses: [GatewayRelayTests.lan, GatewayRelayTests.tail], answered: answered, clock: clock)
            lan.gate(FakeBelfryServer.silence)
        }

        /// Sends `call` and returns once the LAN address has it and `sleepers` limits run.
        func start(_ call: GatewayCall, sleepers: Int) async throws -> Task<GatewayResult, Never> {
            let task = Task { [relay] in await relay.perform(call) }
            #expect(await lan.entered.next() == FakeBelfryServer.silence)
            try #require(await clock.waitForSleepers(sleepers))
            return task
        }

        /// The LAN address, which answered before, is silent now.
        func startAgain(_ call: GatewayCall) async throws -> Task<GatewayResult, Never> {
            _ = await lan.entered.next()
            lan.gate(FakeBelfryServer.silence)
            return try await start(call, sleepers: 2)
        }
    }

    private static let reads: [GatewayCall] = [
        .info(target), .device(target), .terminals(target, labels: [:]), .terminalStatuses(target, ids: ["t1"]),
        .output(target, id: "t1", lines: nil), .rawOutput(target, id: "t1", bytes: 1),
    ]

    @Test(arguments: reads)
    func aSilentAddressDoesNotHoldUpARead(call: GatewayCall) async throws {
        let silent = try Silent()
        let task = try await silent.start(call, sleepers: 1)
        await silent.clock.advance(by: .seconds(1))
        guard case .success = await task.value else {
            Issue.record("expected an answer from the tailnet address")
            return
        }
        #expect(silent.servers.attempts == [Self.lan.host, Self.tail.host])
        #expect(silent.lastWorking == Self.tail)
        #expect(await silent.lan.cancelled.next() == Self.silence)
        #expect(silent.clock.pendingCount == 0)
    }

    @Test func anAddressThatAnswersInTimeIsTheOnlyOneAsked() async throws {
        let silent = try Silent()
        let task = try await silent.start(.device(Self.target), sleepers: 1)
        #expect(await silent.clock.advance(by: .milliseconds(999)) == 0)
        silent.lan.release(Self.silence)
        #expect(await task.value == .success(.device(silent.lan.deviceInfo)))
        #expect(silent.servers.attempts == [Self.lan.host])
    }

    @Test func aSlowFirstAddressCanStillWin() async throws {
        let silent = try Silent()
        silent.tail.gate(Self.silence)
        let task = try await silent.start(.device(Self.target), sleepers: 1)
        await silent.clock.advance(by: .seconds(1))
        #expect(await silent.tail.entered.next() == Self.silence)
        silent.lan.release(Self.silence)
        #expect(await task.value == .success(.device(silent.lan.deviceInfo)))
        #expect(await silent.tail.cancelled.next() == Self.silence)
        #expect(silent.lastWorking == Self.lan)
    }

    @Test func aRefusalFromTheServerEndsTheRace() async throws {
        let silent = try Silent()
        silent.tail.fail(with: BelfryClientError.http(status: 409, message: "not permitted"))
        let task = try await silent.start(.device(Self.target), sleepers: 1)
        await silent.clock.advance(by: .seconds(1))
        #expect(await task.value == .failure(.belfry(.http(status: 409, message: "not permitted"))))
        #expect(await silent.lan.cancelled.next() == Self.silence)
        #expect(silent.lastWorking == nil)
    }

    @Test func theLastAddressesErrorIsReturnedWhicheverFailsFirst() async throws {
        let silent = try Silent()
        silent.lan.fail(with: URLError(.networkConnectionLost))
        silent.tail.fail(with: Self.refused)
        silent.tail.gate(Self.silence)
        let task = try await silent.start(.device(Self.target), sleepers: 1)
        await silent.clock.advance(by: .seconds(1))
        #expect(await silent.tail.entered.next() == Self.silence)
        silent.tail.release(Self.silence)
        silent.lan.release(Self.silence)
        #expect(await task.value == .failure(GatewayCallError(Self.refused)))
    }

    /// The other device answers at once, the server's own address fails only later.
    @Test func anotherKeyDuringTheRaceIsNotTheAnswer() async throws {
        let silent = try Silent()
        silent.lan.fail(with: URLError(.timedOut))
        silent.tail.fail(with: Self.otherKey)
        let task = try await silent.start(.device(Self.target), sleepers: 1)
        await silent.clock.advance(by: .seconds(1))
        silent.lan.release(Self.silence)
        #expect(await task.value == .failure(GatewayCallError(URLError(.timedOut))))
        #expect(silent.servers.attempts == [Self.lan.host, Self.tail.host])
    }

    /// The search before a create or a stream.
    @Test func aSearchWithAnotherKeyAtOneAddressIsUnreachable() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail])
        servers.server(Self.lan.host).fail(with: URLError(.timedOut))
        servers.server(Self.tail.host).fail(with: Self.otherKey)
        guard case .failure(let error) = await relay.locate(Self.target) else {
            Issue.record("expected a failure")
            return
        }
        #expect(error == GatewayCallError(URLError(.timedOut)))
    }

    /// The other addresses are still silent.
    @Test func aRefusalIsReportedWhenTheSearchRunsOut() {
        let refused = GatewayCallError.deviceRefused(Self.deviceRefusal)
        #expect(GatewayRelay.reportedAtBound([refused, GatewayCallError(Self.refused)]) == refused)
        #expect(GatewayRelay.reportedAtBound([GatewayCallError(Self.otherKey)]) == GatewayCallError(URLError(.timedOut)))
        #expect(GatewayRelay.reportedAtBound([]) == GatewayCallError(URLError(.timedOut)))
    }

    @Test func aCancelledReadAsksNoFurtherAddress() async throws {
        let silent = try Silent()
        let task = try await silent.start(.device(Self.target), sleepers: 1)
        task.cancel()
        _ = await task.value
        #expect(silent.servers.attempts == [Self.lan.host])
    }

    @Test(arguments: mutatingCalls)
    func aCallCancelledDuringTheSearchIsNeverSent(call: GatewayCall) async throws {
        let silent = try Silent()
        let task = try await silent.start(call, sleepers: 2)
        task.cancel()
        #expect(await task.value == .failure(.other("cancelled")))
        #expect(silent.lan.calls == [.info])
        #expect(silent.tail.calls.isEmpty)
        #expect(silent.clock.pendingCount == 0)
    }

    @Test func createGoesOnlyToTheAddressThatAnswered() async throws {
        let silent = try Silent()
        let task = try await silent.start(.create(Self.target, CreateTerminalRequest()), sleepers: 2)
        await silent.clock.advance(by: .seconds(1))
        guard case .success(.created) = await task.value else {
            Issue.record("expected the terminal to be created")
            return
        }
        #expect(silent.lan.calls == [.info])
        #expect(silent.tail.calls == [.info, .create(CreateTerminalRequest())])
        #expect(silent.lastWorking == Self.tail)
    }

    @Test func createIsSentOnceWhenItTimesOut() async throws {
        let silent = try Silent()
        silent.tail.createFailure = URLError(.timedOut)
        let task = try await silent.start(.create(Self.target, CreateTerminalRequest()), sleepers: 2)
        await silent.clock.advance(by: .seconds(1))
        #expect(await task.value == .failure(GatewayCallError(URLError(.timedOut))))
        #expect(silent.lan.calls == [.info])
        #expect(silent.tail.calls == [.info, .create(CreateTerminalRequest())])
    }

    @Test(arguments: mutatingCalls)
    func nothingIsSentWhenNoAddressAnswersInFifteenSeconds(call: GatewayCall) async throws {
        let silent = try Silent()
        silent.tail.gate(Self.silence)
        let task = try await silent.start(call, sleepers: 2)
        await silent.clock.advance(by: .seconds(1))
        #expect(await silent.tail.entered.next() == Self.silence)
        #expect(await silent.clock.advance(by: .seconds(14)) == 1)
        // A timeout would leave open whether a run was started or ended.
        #expect(await task.value == .failure(GatewayCallError(URLError(call.isRunCall ? .cannotConnectToHost : .timedOut))))
        #expect(silent.lan.calls == [.info])
        #expect(silent.tail.calls == [.info])
    }

    @Test func aRecentAnswerSkipsTheSearch() async throws {
        let silent = try Silent()
        silent.lan.release(Self.silence)
        _ = await silent.relay.perform(.device(Self.target))
        await silent.clock.advance(by: .seconds(29))
        silent.lan.release(Self.silence)
        _ = await silent.relay.perform(.terminate(Self.target, id: "t1"))
        #expect(silent.lan.calls == [.device, .terminate("t1")])
        #expect(silent.tail.calls.isEmpty)
    }

    /// Asleep or awake: the Mac may wake up on another network.
    @Test(arguments: [false, true])
    func anAnswerThirtySecondsOldIsLookedForAgain(asleep: Bool) async throws {
        let silent = try Silent(answered: Self.lan)
        if asleep { await silent.clock.sleepMac(for: .seconds(30)) } else { await silent.clock.advance(by: .seconds(30)) }
        silent.lan.release(Self.silence)
        silent.lan.release(Self.silence)
        _ = await silent.relay.perform(.terminate(Self.target, id: "t1"))
        #expect(silent.lan.calls == [.info, .terminate("t1")])
    }

    @Test func anAddressThatFailedIsLookedForAgain() async throws {
        let silent = try Silent(answered: Self.lan)
        silent.lan.release(Self.silence)
        silent.lan.fail(with: URLError(.timedOut))
        _ = await silent.relay.perform(.terminate(Self.target, id: "t1"))
        let task = try await silent.startAgain(.terminate(Self.target, id: "t1"))
        await silent.clock.advance(by: .seconds(1))
        #expect(await task.value == .success(.done))
        #expect(silent.lan.calls == [.terminate("t1"), .info])
        #expect(silent.tail.calls == [.info, .terminate("t1")])
    }

    @Test func aNetworkChangeForgetsTheAnswer() async throws {
        let harness = try RelayHarness()
        try harness.folder.store().save(PairedDevice(pin: RelayHarness.serverPin, name: "mini", pairedAt: Date(timeIntervalSince1970: 1_800_000_000)), address: Self.tail)
        try await harness.connect()
        let terminate = GatewayCall.terminate(RelayHarness.target, id: "t1")
        _ = try await harness.call(terminate).get()
        _ = try await harness.call(terminate).get()
        #expect(harness.fake.calls == [.info, .terminate("t1"), .terminate("t1")])
        _ = try await harness.call(.networkChanged(online: true)).get()
        _ = try await harness.call(terminate).get()
        #expect(harness.fake.calls == [.info, .terminate("t1"), .terminate("t1"), .info, .terminate("t1")])
        harness.client.stop()
    }

    @Test func oneAddressIsNeverSearched() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan])
        _ = await relay.perform(.terminate(Self.target, id: "t1"))
        #expect(servers.server(Self.lan.host).calls == [.terminate("t1")])

        let two = try Silent()
        _ = await two.relay.perform(.terminate(GatewayServerTarget(pin: Self.pin.hex, address: Self.tail), id: "t1"))
        #expect(two.tail.calls == [.terminate("t1")])
        #expect(two.lan.calls.isEmpty)
    }

    /// A late copy at another address could undo a newer change.
    @Test(arguments: [GatewayCall.updateDescription(target, id: "t1", description: "a"), .updateTags(target, id: "t1", add: ["a"], remove: [])])
    func updatesAreNeverSentTwiceAtOnce(call: GatewayCall) async throws {
        let silent = try Silent(answered: Self.lan)
        let task = try await silent.start(call, sleepers: 0)
        #expect(silent.clock.pendingCount == 0)
        silent.lan.release(Self.silence)
        guard case .success = await task.value else {
            Issue.record("expected the update to succeed")
            return
        }
        #expect(silent.servers.attempts == [Self.lan.host])
    }
}

nonisolated extension GatewayDataRelayTests {
    @Test func reconnectAttemptRotatesAddresses() async throws {
        let harness = try RelayHarness()
        let second = GatewayServerAddress(kind: .tailnet, host: "mini.ts.net", port: 7443)
        try harness.folder.store().save(PairedDevice(pin: RelayHarness.serverPin, name: "mini", pairedAt: Date(timeIntervalSince1970: 1_800_000_000)), address: second)
        harness.fake.failNextLink(with: URLError(.cannotConnectToHost))
        try await harness.connect()
        let events = AsyncMailbox<GatewayDataEvent>()
        let handle = harness.client.openData(target: RelayHarness.target, open: CounterDataService.open(source: "a")) { events.put($0) }
        let interrupted = await events.next(where: { if case .interrupted = $0 { true } else { false } })
        guard case .interrupted(let first)? = interrupted else {
            Issue.record("expected an interruption")
            return
        }
        #expect(first.attempt == 1)
        #expect(harness.factory.calls.last?.baseURL == RelayHarness.address.baseURL)
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .seconds(1)) == 1)
        _ = try #require(await harness.fake.dataLinks.next())
        #expect(harness.factory.calls.last?.baseURL == second.baseURL)
        handle.close()
        harness.client.stop()
    }
}
