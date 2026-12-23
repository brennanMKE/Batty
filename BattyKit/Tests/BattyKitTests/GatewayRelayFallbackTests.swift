// GatewayRelayFallbackTests.swift

@testable import BattyKit
import BattyGatewayCore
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

    private func makeRelay(_ folder: PairedServerFolder, _ servers: AddressedServers, addresses: [GatewayServerAddress],
                       live: [GatewayServerAddress] = []) throws -> GatewayRelay {
        let store = try folder.store()
        for address in addresses {
            try store.save(PairedDevice(pin: Self.pin, name: "gordon", pairedAt: Date(timeIntervalSince1970: 1_800_000_000)), address: address)
        }
        return GatewayRelay(identity: try DeviceIdentity.ephemeral(name: "gateway"), store: store, makeClient: servers.factory,
                            now: { RelayHarness.now }, liveAddresses: { _ in live })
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
                            now: { RelayHarness.now }, liveAddresses: { discovery.liveAddresses(pin: $0) })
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
    ]

    @Test func createTimeoutDoesNotFallBack() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail])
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
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], live: [Self.bonjour])
        servers.server(Self.lan.host).fail(with: error)
        let result = await relay.perform(call)
        #expect(result == .failure(GatewayCallError(error)))
        #expect(servers.attempts == [Self.lan.host])
    }

    @Test func createRefusedConnectionFallsBack() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail])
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
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail])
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

    @Test func reconnectAttemptsWalkTheSameList() throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try makeRelay(folder, servers, addresses: [Self.lan, Self.tail], live: [Self.bonjour])
        let target = GatewayServerTarget(pin: Self.pin.hex)
        let hosts = try (0..<4).map { try relay.resolve(target, attempt: $0).get().address.host }
        #expect(hosts == [Self.lan.host, Self.tail.host, Self.bonjour.host, Self.lan.host])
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
