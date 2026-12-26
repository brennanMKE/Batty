// GatewayRelayTests.swift

@testable import BattyKit
@testable import BattyGatewayCore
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
        harness.fake.statuses = [.unknown("t9")]
        #expect(try await harness.call(.terminalStatuses(target, ids: ["t9"])).get() == .terminalStatuses([.unknown("t9")]))
        #expect(harness.fake.calls == [.info, .device, .terminals(["batty.project": "p1"]), .create(Self.fullRequest), .terminate("t1"), .forget("t1"),
                                       .terminalStatuses(["t9"])])
        let factoryCalls = harness.factory.calls
        #expect(factoryCalls.count == 7)
        #expect(factoryCalls.allSatisfy {
            $0 == FactoryCall(baseURL: URL(string: "https://127.0.0.1:7443")!, serverPin: RelayHarness.serverPin, identityPin: harness.identity.pin)
        })
        harness.client.stop()
    }

    @Test func updateDescriptionReachesTheServer() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        #expect(try await harness.call(.updateDescription(RelayHarness.target, id: "t1", description: "deploy")).get() == .terminalDescription("deploy"))
        harness.fake.descriptionReply = .some(nil)
        #expect(try await harness.call(.updateDescription(RelayHarness.target, id: "t1", description: nil)).get() == .terminalDescription(nil))
        #expect(harness.fake.calls == [.updateDescription("t1", "deploy"), .updateDescription("t1", nil)])
        harness.client.stop()
    }

    @Test func updateTagsReachesTheServer() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        #expect(try await harness.call(.updateTags(RelayHarness.target, id: "t1", add: ["deploy"], remove: ["old"])).get() == .terminalTags(["deploy"]))
        #expect(harness.fake.calls == [.updateTags("t1", add: ["deploy"], remove: ["old"])])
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

    @Test func rawOutputIsReadUnaltered() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        guard case .connected(let ack) = await harness.client.awaitConnected() else {
            Issue.record("expected a connected helper")
            return
        }
        #expect(ack.readsRawOutput)
        harness.fake.rawBytes = Data([0x1B, 0x5B, 0x33, 0x31, 0x6D, 0xFF, 0x00, 0xC3])
        let reply = try await harness.call(.rawOutput(RelayHarness.target, id: "t1", bytes: 4096)).get()
        #expect(reply == .rawOutput(GatewayRawOutput(bytes: harness.fake.rawBytes, truncated: true)))
        #expect(harness.fake.calls == [.rawOutput("t1", bytes: 4096)])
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
        #expect(try harness.folder.store().server(pinHex: RelayHarness.serverPin.hex)?.lastConnectedAt == nil)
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
        let relay = GatewayRelay(identity: try DeviceIdentity.ephemeral(name: "gateway"), store: store, makeClient: { _, _, _, _ in fake }, reachability: GatewayReachability(clock: TestClock()), now: { RelayHarness.now })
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

    // MARK: - A server that refuses this Mac's certificate (#1290)

    static let deviceRefusal = BelfryDeviceRefused(code: .networkConnectionLost)

    @Test func aRefusedDeviceIsAskedTwice() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.fail(with: Self.deviceRefusal)
        async let result = harness.call(.terminals(RelayHarness.target, labels: [:]))
        try #require(await harness.dataClock.waitForSleepers(1))
        // Not in the same moment, when the same restart or bad link would drop it too.
        await harness.dataClock.advance(by: GatewayRelay.confirmPause - .milliseconds(1))
        #expect(harness.fake.calls == [.terminals([:])])
        await harness.dataClock.advance(by: .milliseconds(1))
        #expect(await result == .failure(.deviceRefused(Self.deviceRefusal)))
        #expect(harness.fake.calls == [.terminals([:]), .info])
        harness.client.stop()
    }

    /// With an answer the second time, or with any other error.
    @Test(arguments: [nil, URLError(.networkConnectionLost), URLError(.timedOut), URLError(.cannotConnectToHost)] as [URLError?])
    func aRefusalThatPassesIsALostConnection(_ second: URLError?) async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.failNext(with: Self.deviceRefusal)
        if let second { harness.fake.failNext(with: second) }
        async let result = harness.call(.terminals(RelayHarness.target, labels: [:]))
        try await harness.passConfirmPause()
        #expect(await result == .failure(GatewayCallError(URLError(.networkConnectionLost))))
        #expect(harness.fake.calls == [.terminals([:]), .info])
        harness.client.stop()
    }

    /// It may have started a terminal although its answer was lost.
    @Test(arguments: [true, false])
    func aRefusedCreateIsSentOnce(refusedAgain: Bool) async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.failNext(with: Self.deviceRefusal)
        if refusedAgain { harness.fake.failNext(with: Self.deviceRefusal) }
        let request = CreateTerminalRequest()
        async let result = harness.call(.create(RelayHarness.target, request))
        try await harness.passConfirmPause()
        guard case .failure(let error) = await result else {
            Issue.record("expected a failure")
            harness.client.stop()
            return
        }
        #expect(error == (refusedAgain ? .deviceRefused(Self.deviceRefusal) : GatewayCallError(URLError(.networkConnectionLost))))
        #expect(!error.provesNothingWasSent)
        #expect(harness.fake.calls == [.create(request), .info])
        harness.client.stop()
    }

    private func relay(_ fake: FakeBelfryServer, _ folder: PairedServerFolder, clock: TestClock) throws -> GatewayRelay {
        let store = try folder.store()
        try store.save(PairedDevice(pin: RelayHarness.serverPin, name: "mini", pairedAt: RelayHarness.now), address: RelayHarness.address)
        return GatewayRelay(identity: try DeviceIdentity.ephemeral(name: "gateway"), store: store, makeClient: { _, _, _, _ in fake },
                            reachability: GatewayReachability(clock: clock), now: { RelayHarness.now })
    }

    /// The network went away after the first drop: the call doesn't wait a minute more.
    @Test func aSecondQuestionWithoutAnAnswerIsGivenUp() async throws {
        let (fake, folder, clock) = (FakeBelfryServer(), PairedServerFolder(), TestClock())
        let relay = try relay(fake, folder, clock: clock)
        fake.failNext(with: Self.deviceRefusal)
        fake.gate(FakeBelfryServer.infoGate)
        let task = Task { await relay.perform(.terminals(RelayHarness.target, labels: [:])) }
        try await clock.passConfirmPause()
        #expect(await fake.entered.next() == FakeBelfryServer.infoGate)
        try #require(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: GatewayRelay.confirmBound) == 1)
        #expect(await task.value == .failure(GatewayCallError(URLError(.networkConnectionLost))))
        #expect(await fake.cancelled.next() == FakeBelfryServer.infoGate)
    }

    @Test func aCancelledCallDoesNotAskAgain() async throws {
        let (fake, folder, clock) = (FakeBelfryServer(), PairedServerFolder(), TestClock())
        let relay = try relay(fake, folder, clock: clock)
        fake.cancelledFailure = Self.deviceRefusal
        fake.gate(FakeBelfryServer.silence)
        let task = Task { await relay.perform(.terminals(RelayHarness.target, labels: [:])) }
        #expect(await fake.entered.next() == FakeBelfryServer.silence)
        task.cancel()
        #expect(await task.value == .failure(GatewayCallError(URLError(.networkConnectionLost))))
        #expect(fake.calls == [.terminals([:])])
        #expect(clock.pendingCount == 0)
    }

    @Test func aCallCancelledDuringThePauseDoesNotAskAgain() async throws {
        let (fake, folder, clock) = (FakeBelfryServer(), PairedServerFolder(), TestClock())
        let relay = try relay(fake, folder, clock: clock)
        fake.fail(with: Self.deviceRefusal)
        let task = Task { await relay.perform(.terminals(RelayHarness.target, labels: [:])) }
        try #require(await clock.waitForSleepers(1))
        task.cancel()
        #expect(await task.value == .failure(GatewayCallError(URLError(.networkConnectionLost))))
        #expect(fake.calls == [.terminals([:])])
        #expect(clock.pendingCount == 0)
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
        let path = harness.folder.hosts.path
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

    @Test func setDefaultReachesTheStoreWithoutAServerCall() async throws {
        let harness = try RelayHarness()
        let other = PairedDevice(pin: KeyPin(hex: "bb22"), name: "gordon", pairedAt: Date(timeIntervalSince1970: 1_800_000_100))
        try harness.folder.store().save(other, address: RelayHarness.address, shortName: "gordon")
        try await harness.connect()
        #expect(try await harness.call(.setDefault(pin: "bb22")).get() == .done)
        #expect(try harness.folder.clientStore.hosts().defaultHost == "gordon")
        #expect(try await harness.call(.setDefault(pin: nil)).get() == .done)
        #expect(try harness.folder.clientStore.hosts().defaultHost == nil)
        #expect(await harness.call(.setDefault(pin: "cc33")) == .failure(.notPaired(pin: "cc33")))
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
        #expect(try harness.folder.store().server(pinHex: RelayHarness.serverPin.hex)?.lastConnectedAt == RelayHarness.now)
        harness.client.stop()
    }

    @Test func failureLeavesLastConnectedAtAlone() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.fail(with: BelfryClientError.http(status: 404, message: "no terminal x"))
        _ = await harness.call(.terminate(RelayHarness.target, id: "x"))
        let reopened = try harness.folder.store()
        #expect(reopened.server(pinHex: RelayHarness.serverPin.hex)?.lastConnectedAt == nil)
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

/// A server that may be bound to an account: without a token every call but `info` is refused
/// for a missing token, and with one each call asks the provider first.
nonisolated final class BoundFakeServer: @unchecked Sendable {
    static let account = AccountRequirements(issuer: "https://id.example.test", audience: "belfry-test", recentSignInSeconds: 600)

    private let lock = NSLock()
    private var tokens: [Bool] = []
    private var infos = 0
    let bound: Bool
    let infoRefuses: Bool

    init(bound: Bool, infoRefuses: Bool = false) {
        self.bound = bound
        self.infoRefuses = infoRefuses
    }

    /// Whether each client the relay built had a token provider.
    var clientsWithToken: [Bool] { lock.withLock { tokens } }
    var infoCount: Int { lock.withLock { infos } }

    var factory: BelfryClientFactory {
        { [self] _, _, _, token in
            lock.withLock { tokens.append(token != nil) }
            return Client(server: self, token: token)
        }
    }

    fileprivate func countInfo() { lock.withLock { infos += 1 } }

    struct Client: BelfryServerCalling {
        let server: BoundFakeServer
        let token: BelfryTokenProvider?

        private func authorize(_ need: BelfryTokenNeed) async throws {
            guard server.bound else { return }
            guard let token else { throw BelfryClientError.unauthorized(BelfryAuthChallenge()) }
            _ = try await token(need)
        }

        func info() async throws -> ServerInfo {
            server.countInfo()
            if server.infoRefuses { throw BelfryClientError.unauthorized(BelfryAuthChallenge()) }
            var info = ServerInfo(name: "mini", serverVersion: "test", keyHash: "aa11")
            info.account = server.bound ? BoundFakeServer.account : nil
            return info
        }

        func device() async throws -> DeviceInfo {
            try await authorize(.signedIn)
            return DeviceInfo(deviceName: "Batty", keyHash: "cc33", permissions: ["controlOwn"])
        }

        func terminals(labels: [String: String]) async throws -> [TerminalInfo] {
            try await authorize(.signedIn)
            return []
        }

        func create(_ request: CreateTerminalRequest) async throws -> CreatedTerminal {
            try await authorize(.recentSignIn(maxAge: nil))
            throw BelfryClientError.invalidResponse
        }

        func terminate(_ id: String) async throws { try await authorize(.recentSignIn(maxAge: nil)) }
        func forget(_ id: String) async throws { try await authorize(.recentSignIn(maxAge: nil)) }

        func terminalStatuses(_ ids: [String]) async throws -> [TerminalRecordStatus] {
            try await authorize(.signedIn)
            return []
        }

        func textOutput(_ id: String, lines: Int?) async throws -> TerminalOutput {
            try await authorize(.signedIn)
            return TerminalOutput(id: id, state: .running, truncated: false, text: "")
        }

        func rawOutput(_ id: String, bytes: Int) async throws -> GatewayRawOutput {
            try await authorize(.signedIn)
            return GatewayRawOutput(bytes: Data(), truncated: false)
        }

        func updateDescription(_ id: String, to description: String?) async throws -> String? {
            try await authorize(.recentSignIn(maxAge: nil))
            return description
        }

        func runs() async throws -> RunList {
            try await authorize(.signedIn)
            return RunList(runs: [])
        }

        func run(_ projectID: String) async throws -> RunStatus {
            try await authorize(.signedIn)
            return GatewayRunCallTests.run
        }

        func startRun(_ projectID: String, _ request: RunStartRequest) async throws -> RunStartResponse {
            try await authorize(.recentSignIn(maxAge: nil))
            return RunStartResponse(started: true, run: GatewayRunCallTests.run)
        }

        func endRun(_ projectID: String, membersRevision: UInt64, run: String?) async throws -> RunEndResponse {
            try await authorize(.recentSignIn(maxAge: nil))
            return GatewayRunCallTests.ended
        }

        func addRunMembers(_ projectID: String, terminals: [String]) async throws -> RunStatus { try await changedRun() }
        func putRunArrangement(_ projectID: String, _ put: RunArrangementPut) async throws -> RunArrangementResult {
            RunArrangementResult(run: try await changedRun().id, arrangementRevision: 1)
        }
        func restartRunSlot(_ projectID: String, slot: String, _ request: RunRestartRequest) async throws -> RunStatus { try await changedRun() }
        func removeRunSlot(_ projectID: String, slot: String) async throws -> RunStatus { try await changedRun() }

        private func changedRun() async throws -> RunStatus {
            try await authorize(.recentSignIn(maxAge: nil))
            return GatewayRunCallTests.run
        }

        func updateTags(_ id: String, add: [String], remove: [String]) async throws -> [String] {
            try await authorize(.recentSignIn(maxAge: nil))
            return add
        }

        func openStream(_ id: String, role: TerminalRole, ifUncontrolled: Bool, replay: StreamReplayRequest?, advertisement: ClientAdvertisement?, name: UUID?) -> any BelfryStreaming {
            FakeBelfryStream()
        }

        func openDataLink() async throws -> any BelfryDataLinking {
            throw BelfryClientError.invalidResponse
        }
    }
}

/// Which calls carry a token: only those to a server whose stored details name an account.
nonisolated extension GatewayRelayTests {
    private func boundRelay(_ server: BoundFakeServer, details: GatewayServerDetails?, asker: FakeTokenAsker) throws -> (GatewayRelay, PairedServerStore, PairedServerFolder) {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(PairedDevice(pin: RelayHarness.serverPin, name: "mini", pairedAt: RelayHarness.now), address: RelayHarness.address)
        if let details {
            var info = ServerInfo(name: "mini", serverVersion: details.serverVersion, keyHash: "aa11")
            info.account = details.account
            try store.recordInfo(info, pin: RelayHarness.serverPin, at: RelayHarness.now)
        }
        let broker = GatewayTokenBroker(now: { RelayHarness.now }, ask: asker.ask)
        let relay = GatewayRelay(identity: try DeviceIdentity.ephemeral(name: "gateway"), store: store, makeClient: server.factory, reachability: GatewayReachability(clock: TestClock()),
                                 now: { RelayHarness.now }, broker: broker)
        return (relay, store, folder)
    }

    private static func issued() -> GatewayTokenResponse.Result {
        .token(GatewayBearerToken(value: "t", expiresAt: RelayHarness.now.addingTimeInterval(3600), authTime: RelayHarness.now))
    }

    @Test func unboundServerGetsNilProvider() async throws {
        let server = BoundFakeServer(bound: false)
        let asker = FakeTokenAsker { _, _ in Self.issued() }
        let (relay, _, folder) = try boundRelay(server, details: GatewayServerDetails(serverVersion: "1", platform: nil, capabilities: nil, learnedAt: RelayHarness.now), asker: asker)
        #expect(relay.tokenProvider(pin: RelayHarness.serverPin) == nil)
        #expect(await relay.perform(.terminals(RelayHarness.target, labels: [:])) == .success(.terminals([])))
        #expect(await relay.perform(.terminate(RelayHarness.target, id: "t1")) == .success(.done))
        #expect(server.clientsWithToken == [false, false])
        #expect(server.infoCount == 0)
        #expect(asker.count == 0)
        _ = folder
    }

    @Test func boundServerGetsProvider() async throws {
        let server = BoundFakeServer(bound: true)
        let asker = FakeTokenAsker { _, _ in Self.issued() }
        let details = GatewayServerDetails(serverVersion: "1", platform: nil, capabilities: nil, learnedAt: RelayHarness.now, account: BoundFakeServer.account)
        let (relay, _, folder) = try boundRelay(server, details: details, asker: asker)
        #expect(await relay.perform(.terminals(RelayHarness.target, labels: [:])) == .success(.terminals([])))
        guard case .success(.device) = await relay.perform(.device(RelayHarness.target)) else {
            Issue.record("expected the device")
            return
        }
        #expect(server.clientsWithToken == [true, true])
        // Cached: one ask for both calls.
        #expect(asker.count == 1)
        _ = folder
    }

    @Test func missingTokenRefusalLearnsAccountAndRetriesOnce() async throws {
        let server = BoundFakeServer(bound: true)
        let asker = FakeTokenAsker { _, _ in Self.issued() }
        let (relay, store, folder) = try boundRelay(server, details: nil, asker: asker)
        #expect(await relay.perform(.terminals(RelayHarness.target, labels: [:])) == .success(.terminals([])))
        #expect(server.clientsWithToken == [false, true])
        #expect(server.infoCount == 1)
        #expect(store.server(pinHex: RelayHarness.serverPin.hex)?.details?.account == BoundFakeServer.account)
        // Learned once: the next call goes out with the provider straight away.
        _ = await relay.perform(.terminals(RelayHarness.target, labels: [:]))
        #expect(server.clientsWithToken == [false, true, true])
        #expect(server.infoCount == 1)
        _ = folder
    }

    @Test func learnedAccountWithoutSignInIsSignInRequired() async throws {
        let server = BoundFakeServer(bound: true)
        let asker = FakeTokenAsker { _, _ in .signInRequired(recent: false) }
        let (relay, _, folder) = try boundRelay(server, details: nil, asker: asker)
        let result = await relay.perform(.terminals(RelayHarness.target, labels: [:]))
        #expect(result == .failure(.signInRequired(GatewaySignInNeeded(account: BoundFakeServer.account, serverName: "cameron", recent: false, appUnavailable: false))))
        #expect(server.clientsWithToken == [false, true])
        _ = folder
    }

    @Test func infoNeverRetriesForToken() async throws {
        let server = BoundFakeServer(bound: true, infoRefuses: true)
        let asker = FakeTokenAsker { _, _ in Self.issued() }
        let (relay, _, folder) = try boundRelay(server, details: nil, asker: asker)
        guard case .failure(.belfry(.unauthorized)) = await relay.perform(.info(RelayHarness.target)) else {
            Issue.record("expected the refusal")
            return
        }
        #expect(server.clientsWithToken == [false])
        #expect(server.infoCount == 1)
        #expect(asker.count == 0)
        _ = folder
    }
}
