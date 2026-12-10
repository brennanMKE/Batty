// GatewayRelayTests.swift

@testable import BattyKit
import BattyGatewayCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Darwin
import Foundation
import GatewayProtocol
import Testing

nonisolated struct GatewayRelayTests {
    static let belfryErrors: [BelfryClientError] = [
        .http(status: 409, message: "not permitted: this device may not create terminals"),
        .http(status: 400, message: "working directory not found"),
        .http(status: 404, message: "no terminal x"),
        .invalidResponse,
        .protocolMismatch(server: 2...3),
        .unauthorized(BelfryAuthChallenge()),
        .unauthorized(BelfryAuthChallenge(error: .invalidToken)),
        .unauthorized(BelfryAuthChallenge(error: .insufficientUserAuthentication, description: "sign in again", maxAge: 600)),
        .http(status: 500, message: "the server couldn't save the pairing"),
        .limit(.terminalLimit(limit: 32, active: 32, scope: .device, usage: usage)),
        .limit(.terminalLimit(limit: 16, active: 16, scope: .agent, usage: usage)),
        .limit(.terminalLimit(limit: 128, active: 128, scope: .server, usage: usage)),
        .limit(.rateLimited(retryAfterSeconds: 7, usage: usage)),
        .limit(.atCapacity),
    ]

    /// Every field set and non-zero, so a dropped field shows.
    static let usage = TerminalUsage(
        active: 3, activeLimit: 32, agentActive: 2, agentLimit: 16, createsRemaining: 1, refillSeconds: 9,
        server: ServerUsage(active: 7, limit: 128)
    )

    static let fullRequest = CreateTerminalRequest(
        workingDirectory: "/tmp", command: "zsh", columns: 100, rows: 30, labels: ["batty.project": "p1", "batty.slot": "2"],
        kind: .pipe, controllerPolicy: .creatorOnly, exportSecrets: [.control, .status], purpose: .agent
    )

    @Test func eachCallReachesTheServerWithItsArguments() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let target = RelayHarness.target
        #expect(try await harness.call(.info(target)).get() == .info(harness.fake.serverInfo))
        #expect(try await harness.call(.device(target)).get() == .device(harness.fake.deviceInfo))
        #expect(try await harness.call(.terminals(target, labels: ["batty.project": "p1"])).get() == .terminals([]))
        var expected = harness.fake.created.terminal
        expected.labels = Self.fullRequest.labels
        expected.purpose = .agent
        #expect(try await harness.call(.create(target, Self.fullRequest)).get() == .created(expected, usage: Self.usage))
        #expect(try await harness.call(.terminate(target, id: "t1")).get() == .done)
        #expect(try await harness.call(.forget(target, id: "t1")).get() == .done)
        #expect(harness.fake.calls == [.info, .device, .terminals(["batty.project": "p1"]), .create(Self.fullRequest), .terminate("t1"), .forget("t1")])
        let factoryCalls = harness.factory.calls
        #expect(factoryCalls.count == 6)
        #expect(factoryCalls.allSatisfy {
            $0 == FactoryCall(baseURL: URL(string: "https://127.0.0.1:7443")!, serverPin: RelayHarness.serverPin, identityPin: harness.identity.pin)
        })
        harness.client.stop()
    }

    @Test func outputRelaysLinesAndTextFormat() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let reply = try await harness.call(.output(RelayHarness.target, id: "t1", lines: 20)).get()
        #expect(reply == .output(TerminalOutput(id: "t1", state: .running, truncated: false, text: harness.fake.outputText)))
        #expect(harness.fake.calls == [.output("t1", lines: 20)])
        harness.client.stop()
    }

    @Test func outputNotFoundMapsToGone() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.fail(with: BelfryClientError.http(status: 404, message: "no terminal t9"))
        let result = await harness.call(.output(RelayHarness.target, id: "t9", lines: nil))
        guard case .failure(let error) = result else {
            Issue.record("expected a failure")
            return
        }
        #expect(RemoteTerminalError(error, operation: RemoteOperation(.output(RelayHarness.target, id: "t9", lines: nil)), serverName: "mini").kind == .gone)
        harness.client.stop()
    }

    @Test func labelsSurviveCreateAndList() async throws {
        let harness = try RelayHarness()
        let labels = ["batty.project": "p1", "batty.slot": "3"]
        harness.fake.list = [
            TerminalInfo(id: "a", title: "a", createdAt: RelayHarness.now, columns: 80, rows: 24, labels: labels),
            TerminalInfo(id: "b", title: "b", createdAt: RelayHarness.now, columns: 80, rows: 24, labels: ["batty.project": "p2"]),
        ]
        try await harness.connect()
        let request = CreateTerminalRequest(labels: labels, purpose: .agent)
        guard case .created(let created, _) = try await harness.call(.create(RelayHarness.target, request)).get() else {
            Issue.record("expected created")
            return
        }
        #expect(created.labels == labels)
        #expect(created.purpose == .agent)
        #expect(harness.fake.calls == [.create(request)])
        let listed = try await harness.call(.terminals(RelayHarness.target, labels: ["batty.project": "p1"])).get()
        #expect(listed == .terminals([harness.fake.list[0]]))
        harness.client.stop()
    }

    @Test func everyBelfryErrorReachesTheAppIntact() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        for error in Self.belfryErrors {
            harness.fake.fail(with: error)
            let result = await harness.call(.info(RelayHarness.target))
            #expect(result == .failure(.belfry(GatewayBelfryError(error))))
            if case .failure(.belfry(let mirror)) = result {
                #expect(mirror.belfryClientError == error)
            }
        }
        harness.client.stop()
    }

    @Test func successThatCannotBeRecordedStillSucceeds() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        chmod(harness.folder.belfryFolder.path, 0o500)
        let result = await harness.call(.info(RelayHarness.target))
        chmod(harness.folder.belfryFolder.path, 0o700)
        #expect(result == .success(.info(harness.fake.serverInfo)))
        #expect(try harness.folder.store().server(pin: RelayHarness.serverPin)?.lastConnectedAt == nil)
        harness.client.stop()
    }

    static let linuxInfo = ServerInfo(
        name: "box", serverVersion: "0.9.0", keyHash: "aa11",
        platform: ServerPlatform(os: .linux, osVersion: "6.8.0", architecture: "x86_64", hostName: "box"),
        capabilities: ["host/1", "logs/1+journald"]
    )

    @Test func infoCallRecordsServerDetails() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo = Self.linuxInfo
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let details = try harness.folder.store().servers().first?.details
        #expect(details == GatewayServerDetails(info: Self.linuxInfo, at: RelayHarness.now))
        #expect(details?.learnedAt == RelayHarness.now)
        harness.client.stop()
    }

    @Test func failedInfoKeepsTheLastDetails() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo = Self.linuxInfo
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let before = try #require(try harness.folder.store().servers().first?.details)
        harness.fake.fail(with: URLError(.cannotConnectToHost))
        guard case .failure = await harness.call(.info(RelayHarness.target)) else {
            Issue.record("expected a failure")
            return
        }
        #expect(try harness.folder.store().servers().first?.details == before)
        harness.client.stop()
    }

    @Test func otherCallsDoNotTouchDetails() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo = Self.linuxInfo
        try await harness.connect()
        _ = try await harness.call(.terminals(RelayHarness.target, labels: [:])).get()
        _ = try await harness.call(.device(RelayHarness.target)).get()
        #expect(try harness.folder.store().servers().first?.details == nil)
        harness.client.stop()
    }

    @Test func refreshInfoIgnoresFailure() async throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(PairedDevice(pin: RelayHarness.serverPin, name: "mini", pairedAt: RelayHarness.now), address: RelayHarness.address)
        let fake = FakeBelfryServer()
        fake.fail(with: URLError(.cannotConnectToHost))
        let relay = GatewayRelay(identity: try DeviceIdentity.ephemeral(name: "gateway"), store: store, makeClient: { _, _, _ in fake }, now: { RelayHarness.now })
        await relay.refreshInfo(pinHex: RelayHarness.serverPin.hex)
        #expect(fake.calls == [.info])
        #expect(store.servers().first?.details == nil)
    }

    @Test func transportErrorsReachTheApp() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.fail(with: URLError(.clientCertificateRequired))
        guard case .failure(.transport(let domain, let code, _)) = await harness.call(.terminals(RelayHarness.target, labels: [:])) else {
            Issue.record("expected a transport error")
            return
        }
        #expect(domain == NSURLErrorDomain)
        #expect(code == -1206)
        harness.client.stop()
    }

    @Test func refusalIsReturnedOnceWithoutRetry() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.fail(with: BelfryClientError.http(status: 409, message: "not permitted: the server can't identify this device"))
        let result = await harness.call(.terminals(RelayHarness.target, labels: [:]))
        #expect(result == .failure(.belfry(.http(status: 409, message: "not permitted: the server can't identify this device"))))
        #expect(harness.fake.calls == [.terminals([:])])
        #expect(harness.factory.calls.count == 1)
        harness.client.stop()
    }

    @Test func callsFailWithKeyUnavailableWhileTheKeyHasFailed() async throws {
        let harness = try RelayHarness(keyFailure: "can't read the key")
        try await harness.connect()
        #expect(await harness.call(.info(RelayHarness.target)) == .failure(.keyUnavailable(reason: "can't read the key")))
        #expect(await harness.call(.servers) == .failure(.keyUnavailable(reason: "can't read the key")))
        #expect(harness.fake.calls.isEmpty)
        harness.client.stop()
    }

    @Test func callsFailWithStoreUnreadableAndRecoverWhenFixed() async throws {
        let harness = try RelayHarness()
        let path = harness.folder.servers.path
        chmod(path, 0)
        try await harness.connect()
        guard case .failure(.storeUnreadable(let reason)) = await harness.call(.info(RelayHarness.target)) else {
            Issue.record("expected storeUnreadable")
            return
        }
        #expect(reason.contains(path))
        #expect(harness.fake.calls.isEmpty)
        chmod(path, 0o600)
        #expect(try await harness.call(.info(RelayHarness.target)).get() == .info(harness.fake.serverInfo))
        harness.client.stop()
    }

    @Test func unknownPinIsNotPaired() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        #expect(await harness.call(.info(GatewayServerTarget(pin: "ffff"))) == .failure(.notPaired(pin: "ffff")))
        #expect(harness.fake.calls.isEmpty)
        harness.client.stop()
    }

    @Test func renameReachesTheStoreWithoutAServerCall() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        #expect(try await harness.call(.rename(pin: RelayHarness.serverPin.hex, shortName: "joe")).get() == .done)
        guard case .servers(let list) = try await harness.call(.servers).get() else {
            Issue.record("expected servers")
            return
        }
        #expect(list.map(\.shortName) == ["joe"])
        #expect(harness.fake.calls.isEmpty)
        #expect(harness.factory.calls.isEmpty)
        harness.client.stop()
    }

    @Test func renameTakenNameIsReported() async throws {
        let harness = try RelayHarness()
        let other = PairedDevice(pin: KeyPin(hex: "bb22"), name: "gordon", pairedAt: Date(timeIntervalSince1970: 1_800_000_100))
        try harness.folder.store().save(other, address: RelayHarness.address, shortName: "gordon")
        try await harness.connect()
        #expect(await harness.call(.rename(pin: RelayHarness.serverPin.hex, shortName: "gordon")) == .failure(.nameTaken(name: "gordon")))
        #expect(harness.fake.calls.isEmpty)
        harness.client.stop()
    }

    @Test func removeDropsTheServerWithoutAServerCall() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        #expect(try await harness.call(.remove(pin: RelayHarness.serverPin.hex)).get() == .done)
        #expect(try await harness.call(.servers).get() == .servers([]))
        #expect(harness.fake.calls.isEmpty)
        #expect(harness.factory.calls.isEmpty)
        #expect(try harness.folder.store().server(pin: RelayHarness.serverPin) == nil)
        harness.client.stop()
    }

    @Test func removeUnknownPinIsNotPaired() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        #expect(await harness.call(.remove(pin: "ffff")) == .failure(.notPaired(pin: "ffff")))
        harness.client.stop()
    }

    @Test func serverWithNoAddressIsReported() async throws {
        let harness = try RelayHarness(seedAddress: nil)
        try await harness.connect()
        #expect(await harness.call(.info(RelayHarness.target)) == .failure(.noAddress(pin: RelayHarness.serverPin.hex)))
        #expect(harness.fake.calls.isEmpty)
        harness.client.stop()
    }

    @Test func addressOverrideIsUsed() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let other = GatewayServerAddress(kind: .tailnet, host: "mini.tail1234.ts.net", port: 8443)
        _ = try await harness.call(.info(GatewayServerTarget(pin: RelayHarness.serverPin.hex, address: other))).get()
        #expect(harness.factory.calls.map(\.baseURL) == [URL(string: "https://mini.tail1234.ts.net:8443")!])
        harness.client.stop()
    }

    @Test func successRecordsLastConnectedAtAndWorkingAddress() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        _ = try await harness.call(.device(RelayHarness.target)).get()
        let servers = try await harness.call(.servers).get()
        guard case .servers(let list) = servers, let server = list.first else {
            Issue.record("expected one server")
            return
        }
        #expect(server.lastConnectedAt == RelayHarness.now)
        #expect(server.lastWorkingAddress == RelayHarness.address)
        #expect(try harness.folder.store().server(pin: RelayHarness.serverPin)?.lastConnectedAt == RelayHarness.now)
        harness.client.stop()
    }

    @Test func failureLeavesLastConnectedAtAlone() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.fail(with: BelfryClientError.http(status: 404, message: "no terminal x"))
        _ = await harness.call(.terminate(RelayHarness.target, id: "x"))
        let reopened = try harness.folder.store()
        #expect(reopened.server(pin: RelayHarness.serverPin)?.lastConnectedAt == nil)
        #expect(reopened.servers().first?.lastWorkingAddress == nil)
        harness.client.stop()
    }

    @Test func responsesFollowRequestIdsOutOfOrder() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.gate("first")
        harness.fake.gate("second")
        let first = Task { await harness.call(.terminate(RelayHarness.target, id: "first")) }
        #expect(await harness.fake.entered.next() == "first")
        let second = Task { await harness.call(.forget(RelayHarness.target, id: "second")) }
        #expect(await harness.fake.entered.next() == "second")
        harness.fake.release("second")
        #expect(await second.value == .success(.done))
        harness.fake.release("first")
        #expect(await first.value == .success(.done))
        harness.client.stop()
    }

    @Test func largeTerminalListArrivesWhole() async throws {
        let harness = try RelayHarness()
        let body = String(repeating: "x", count: 15 * 1024)
        harness.fake.list = (0..<200).map { index in
            TerminalInfo(id: "t\(index)", title: "t\(index)", createdAt: RelayHarness.now, columns: 80, rows: 24,
                         status: TerminalStatus(schema: "test/1", body: body))
        }
        try await harness.connect()
        let reply = try await harness.call(.terminals(RelayHarness.target, labels: [:])).get()
        #expect(reply == .terminals(harness.fake.list))
        harness.client.stop()
    }

    @Test func responseOverTheFrameLimitIsTooLarge() async throws {
        let harness = try RelayHarness(maxResponseLength: 4096)
        harness.fake.list = (0..<20).map { index in
            TerminalInfo(id: "t\(index)", title: "t\(index)", createdAt: RelayHarness.now, columns: 80, rows: 24,
                         status: TerminalStatus(schema: "test/1", body: String(repeating: "y", count: 1024)))
        }
        try await harness.connect()
        guard case .failure(.responseTooLarge(let bytes)) = await harness.call(.terminals(RelayHarness.target, labels: [:])) else {
            Issue.record("expected responseTooLarge")
            return
        }
        #expect(bytes > 4096)
        // The channel is still usable.
        #expect(try await harness.call(.info(RelayHarness.target)).get() == .info(harness.fake.serverInfo))
        harness.client.stop()
    }

    @Test func pendingCallsFailWhenTheGatewayCloses() async throws {
        let opener = GatewaySocketPairOpener()
        let peer = RawGatewayPeer(fd: opener.peerFD)
        let client = GatewayClient(opener: opener, clock: TestClock())
        let statuses = AsyncMailbox<GatewayClient.Status>()
        client.observeStatus { statuses.put($0) }
        client.start()
        guard case .hello? = await peer.messages.next() else {
            Issue.record("no hello")
            return
        }
        peer.send(.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelTests.readyKey)))
        _ = await statuses.next { if case .connected = $0 { true } else { false } }
        let waiting = Task { () -> Result<GatewayReply, GatewayCallError> in
            do throws(GatewayCallError) { return .success(try await client.call(.servers)) } catch { return .failure(error) }
        }
        guard case .request? = await peer.messages.next() else {
            Issue.record("no request")
            return
        }
        peer.close()
        guard case .failure(.gatewayUnavailable) = await waiting.value else {
            Issue.record("expected gatewayUnavailable")
            return
        }
    }

    @Test func callWhileDisconnectedFailsAtOnce() async {
        let client = GatewayClient(opener: FailingGatewayOpener(), clock: TestClock())
        do throws(GatewayCallError) {
            _ = try await client.call(.servers)
            Issue.record("expected a failure")
        } catch {
            guard case .gatewayUnavailable = error else {
                Issue.record("expected gatewayUnavailable, got \(error)")
                return
            }
        }
    }

    @Test func clientClosingCancelsInFlightCalls() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.gate("held")
        let waiting = Task { await harness.call(.terminate(RelayHarness.target, id: "held")) }
        #expect(await harness.fake.entered.next() == "held")
        harness.client.stop()
        #expect(await harness.fake.cancelled.next() == "held")
        guard case .failure(.gatewayUnavailable) = await waiting.value else {
            Issue.record("expected gatewayUnavailable")
            return
        }
    }

    @Test func requestBeforeHelloIsRejected() async throws {
        let (serviceFD, peerFD) = GatewaySocketPair.make()
        let service = GatewayService(keyStatus: { GatewayChannelTests.readyKey }, onIdle: {})
        service.addClient(fd: serviceFD)
        let peer = RawGatewayPeer(fd: peerFD)
        peer.send(.request(GatewayRequest(id: 1, call: .servers)))
        guard case .error(let error)? = await peer.messages.next() else {
            Issue.record("expected an error")
            return
        }
        #expect(error.code == .helloRequired)
        #expect(await peer.closed.next() == true)
    }
}
