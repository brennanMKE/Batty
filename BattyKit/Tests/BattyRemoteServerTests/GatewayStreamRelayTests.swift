// GatewayStreamRelayTests.swift

@testable import BattyGatewayTestSupport
@testable import BattyHostTestSupport
import BattyChannelCore
@testable import BattyKit
@testable import BattyGatewayCore
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Darwin
import Foundation
import GatewayProtocol
import Testing

/// A real `GatewayService` and `GatewayClient` over a socket pair, with a
/// scripted Belfry stream behind the relay.
nonisolated struct GatewayStreamRelayTests {
    private struct Attached {
        var handle: GatewayStreamHandle
        var events: AsyncMailbox<GatewayStreamEvent>
        var opened: OpenedStream
    }

    private func attach(_ harness: RelayHarness, target: GatewayServerTarget = RelayHarness.target, role: TerminalRole = .controller, ifUncontrolled: Bool = false, since: UInt64? = nil, resume: Bool = false, accepts: [String] = [], app: String? = nil) async throws -> Attached {
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = harness.client.openStream(target: target, terminalID: "t1", role: role, ifUncontrolled: ifUncontrolled, since: since, resume: resume, accepts: accepts, app: app) { events.put($0) }
        let opened = try #require(await harness.fake.openedStreams.next())
        return Attached(handle: handle, events: events, opened: opened)
    }

    private func ended(_ events: AsyncMailbox<GatewayStreamEvent>) async -> (GatewayStreamEnded.Reason, TerminalInfo?)? {
        guard case .ended(let reason, let terminal)? = await events.next(where: { if case .ended = $0 { true } else { false } }) else { return nil }
        return (reason, terminal)
    }

    @Test func framesReachTheAppInOrder() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        #expect(attached.opened.terminalID == "t1")
        #expect(attached.opened.role == .controller)
        let grid = TerminalGrid(columns: 100, rows: 30)
        attached.opened.stream.yield(.replay(Data("ab".utf8)), .replayEnd, .geometry(grid), .output(Data("cd".utf8)))
        #expect(await attached.events.next() == .frame(.replay(Data("ab".utf8))))
        #expect(await attached.events.next() == .frame(.replayEnd))
        #expect(await attached.events.next() == .frame(.geometry(grid)))
        #expect(await attached.events.next() == .frame(.output(Data("cd".utf8))))
        harness.client.stop()
    }

    @Test func appInputReachesTheServerStream() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.handle.send(.input(Data("ls\r".utf8)))
        attached.handle.send(.resize(TerminalGrid(columns: 90, rows: 20)))
        #expect(await attached.opened.stream.sent.next() == .input(Data("ls\r".utf8)))
        #expect(await attached.opened.stream.sent.next() == .resize(TerminalGrid(columns: 90, rows: 20)))
        harness.client.stop()
    }

    /// A close right after the answer would drop what still waits there (#1339).
    @Test func aFlushWaitsForWhatWasSentBefore() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        let results = AsyncMailbox<Bool>()
        attached.opened.stream.sendResults = results
        attached.handle.send(.input(Data("answer".utf8)))
        #expect(await attached.opened.stream.sent.next() == .input(Data("answer".utf8)))
        let answers = AsyncMailbox<Bool>()
        let flush = Task { answers.put(await attached.handle.flushed()) }
        // A call after the flush was asked for proves that nothing else holds the gateway.
        _ = try await harness.call(.info(RelayHarness.target)).get()
        #expect(answers.buffered.isEmpty)
        results.put(true)
        #expect(await answers.next() == true)
        await flush.value

        attached.handle.send(.input(Data("lost".utf8)))
        results.put(false)
        #expect(await attached.handle.flushed() == false)
        harness.client.stop()
    }

    @Test func aFlushOfAClosedStreamConfirmsNothing() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.handle.send(.input(Data("answer".utf8)))
        #expect(await attached.handle.flushed())
        attached.handle.close()
        #expect(await attached.handle.flushed() == false)
        harness.client.stop()
    }

    @Test func appCloseClosesTheBelfryStreamWithoutTerminate() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.handle.close()
        #expect(await attached.opened.stream.closed.next() == true)
        // A call after the close proves the close was handled first.
        _ = try await harness.call(.info(RelayHarness.target)).get()
        #expect(!harness.fake.calls.contains { if case .terminate = $0 { true } else { false } })
        #expect(attached.events.buffered.isEmpty)
        harness.client.stop()
    }

    @Test func clientDisconnectClosesItsStreams() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        harness.client.stop()
        #expect(await attached.opened.stream.closed.next() == true)
        guard case (.failed(.gatewayUnavailable), _)? = await ended(attached.events) else {
            Issue.record("expected gatewayUnavailable")
            return
        }
    }

    private static let t1 = TerminalInfo(id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 1_800_000_000), columns: 80, rows: 24)

    @Test func errorBeforeReplayEndIsRefused() async throws {
        let harness = try RelayHarness()
        harness.fake.list = [Self.t1]
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.error("not permitted: observe only"))
        attached.opened.stream.finish(throwing: URLError(.networkConnectionLost))
        let end = await ended(attached.events)
        #expect(end?.0 == .refused("not permitted: observe only"))
        #expect(end?.1 == nil)
        #expect(harness.fake.calls.contains(.terminals([:])))
        harness.client.stop()
    }

    /// Belfry refuses an unknown id with an `error` frame and 1008, like
    /// any other refusal: the list lookup tells it apart.
    @Test func errorBeforeReplayEndForAnAbsentTerminalIsGone() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.error("no terminal t1"))
        attached.opened.stream.finish(throwing: URLError(.networkConnectionLost))
        #expect(await ended(attached.events)?.0 == .gone)
        #expect(harness.fake.calls.contains(.terminals([:])))
        harness.client.stop()
    }

    @Test func errorBeforeReplayEndWithProbeFailingStaysRefused() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        harness.fake.fail(with: BelfryClientError.http(status: 409, message: "not permitted"))
        attached.opened.stream.yield(.error("not permitted: observe only"))
        attached.opened.stream.finish(throwing: URLError(.networkConnectionLost))
        #expect(await ended(attached.events)?.0 == .refused("not permitted: observe only"))
        #expect(harness.fake.calls.contains(.terminals([:])))
        harness.client.stop()
    }

    /// Belfry 0087 sends a `refusal` frame before the refusal's `error`: it
    /// is relayed, and the `error` still decides the end.
    @Test func refusalFrameBeforeTheErrorStillEndsAsRefused() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        let refusal = StreamRefusal(reason: StreamRefusalReason.sincePastEnd, message: "since 9 is past the terminal's output (3)")
        attached.opened.stream.yield(.refusal(refusal), .error(refusal.message))
        attached.opened.stream.finish(throwing: URLError(.networkConnectionLost))
        #expect(await attached.events.next() == .frame(.refusal(refusal)))
        #expect(await ended(attached.events)?.0 == .refused(refusal.message))
        #expect(!harness.fake.calls.contains { if case .terminals = $0 { true } else { false } })
        harness.client.stop()
    }

    /// A `stream.geometryFirst` server's leading `geometry` reaches the app
    /// before the replay, in order.
    @Test func leadingGeometryReachesTheAppBeforeTheReplay() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        let grid = TerminalGrid(columns: 132, rows: 43)
        attached.opened.stream.yield(.geometry(grid), .replay(Data("ab".utf8)), .replayEnd, .geometry(grid))
        #expect(await attached.events.next() == .frame(.geometry(grid)))
        #expect(await attached.events.next() == .frame(.replay(Data("ab".utf8))))
        #expect(await attached.events.next() == .frame(.replayEnd))
        #expect(await attached.events.next() == .frame(.geometry(grid)))
        harness.client.stop()
    }

    @Test func ifUncontrolledReachesTheBelfryStream() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness, role: .controller, ifUncontrolled: true)
        #expect(attached.opened.ifUncontrolled == true)
        harness.client.stop()
    }

    @Test func ifUncontrolledIsNotSentForAnObserver() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness, role: .observer, ifUncontrolled: true)
        #expect(attached.opened.ifUncontrolled == false)
        harness.client.stop()
    }

    @Test func aControllerIsNamedAndAnObserverIsNot() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let name = GatewayStreamName.of(terminalID: "t1", client: ServiceNames.current.cliCommandName)
        // Also for Take Control, which doesn't ask who has it.
        for ifUncontrolled in [true, false] {
            #expect(try await attach(harness, role: .controller, ifUncontrolled: ifUncontrolled).opened.name == name)
        }
        #expect(try await attach(harness, role: .observer).opened.name == nil)
        harness.client.stop()
    }

    @Test func theNameIsTheSameAfterEachReconnect() async throws {
        var names: [UUID?] = []
        // Two helpers, each with a stream that is lost.
        for _ in 0..<2 {
            let harness = try RelayHarness()
            try await harness.connect()
            for _ in 0..<2 {
                let attached = try await attach(harness, ifUncontrolled: true)
                names.append(attached.opened.name)
                attached.opened.stream.finish(throwing: URLError(.networkConnectionLost))
                _ = await ended(attached.events)
            }
            harness.client.stop()
        }
        #expect(names.count == 4 && Set(names).count == 1 && names[0] != nil)
    }

    @Test func controlledEndIsReportedAsControlled() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness, ifUncontrolled: true)
        attached.opened.stream.yield(.error("controlled"))
        attached.opened.stream.finish(throwing: BelfryStreamEnd.controlled(reason: "controlled"))
        let end = await ended(attached.events)
        #expect(end?.0 == .controlled)
        #expect(end?.1 == nil)
        #expect(!harness.fake.calls.contains { if case .terminals = $0 { true } else { false } })
        harness.client.stop()
    }

    @Test func failureBeforeReplayEndWithTerminalAbsentIsGone() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.finish(throwing: URLError(.badServerResponse))
        #expect(await ended(attached.events)?.0 == .gone)
        #expect(harness.fake.calls.contains(.terminals([:])))
        harness.client.stop()
    }

    @Test func failureBeforeReplayEndWithTerminalPresentCarriesIt() async throws {
        let harness = try RelayHarness()
        harness.fake.list = [TerminalInfo(id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 1_800_000_000), columns: 80, rows: 24, controller: "Other Mac")]
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.finish(throwing: URLError(.networkConnectionLost))
        guard case (.failed(.transport), let terminal?)? = await ended(attached.events) else {
            Issue.record("expected a transport failure with the terminal")
            return
        }
        #expect(terminal.controller == "Other Mac")
        harness.client.stop()
    }

    @Test func failureBeforeReplayEndWithProbeRefusedKeepsTheError() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        harness.fake.fail(with: BelfryClientError.http(status: 409, message: "not permitted"))
        attached.opened.stream.finish(throwing: URLError(.badServerResponse))
        #expect(await ended(attached.events)?.0 == .failed(.belfry(.http(status: 409, message: "not permitted"))))
        harness.client.stop()
    }

    // MARK: - The server's other addresses (#1117)

    /// A relay for a server with a LAN and a tailnet address, whose LAN
    /// address is gone. The LAN one is tried first.
    private struct MovedAway {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay: GatewayRelay
        let clock = TestClock()
        let livenessClock = TestClock()
        let liveness: GatewayLiveness
        let ends = AsyncMailbox<GatewayStreamEnded>()
        let delivered = AsyncMailbox<Data>()
        let silences = AsyncMailbox<Bool>()
        var lan: FakeBelfryServer { servers.server(GatewayRelayTests.lan.host) }
        var tail: FakeBelfryServer { servers.server(GatewayRelayTests.tail.host) }

        /// With `lanAnswered`, the LAN address answered just before it went away, so a stream
        /// still opens there without looking for the server.
        init(lanAnswered: Bool = true) throws {
            liveness = GatewayLiveness(clock: livenessClock)
            let store = try folder.store()
            for address in [GatewayRelayTests.lan, GatewayRelayTests.tail] {
                try store.save(PairedDevice(pin: GatewayRelayTests.pin, name: "gordon", pairedAt: Date(timeIntervalSince1970: 1_800_000_000)), address: address)
            }
            relay = GatewayRelay(identity: try DeviceIdentity.ephemeral(name: "gateway"), store: store, makeClient: servers.factory,
                                 reachability: GatewayReachability(clock: clock), now: { RelayHarness.now })
            if lanAnswered { relay.reachability.answered(GatewayRelayTests.lan, pin: GatewayRelayTests.pin) }
            lan.fail(with: GatewayRelayTests.refused)
            tail.list = [TerminalInfo(id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 1_800_000_000), columns: 80, rows: 24)]
        }

        func open(address: GatewayServerAddress? = nil) -> GatewayStreamRelay {
            let (ends, delivered, silences) = (ends, delivered, silences)
            let stream = GatewayStreamRelay(
                open: GatewayStreamOpen(streamID: 1, target: GatewayServerTarget(pin: GatewayRelayTests.pin.hex, address: address), terminalID: "t1", role: .observer),
                clientName: "batty", relay: relay, deliver: { delivered.put($0); return true }, capabilityAsks: GatewayCapabilityAsks(clock: TestClock()),
                liveness: liveness, onSilence: { silences.put($0) }, onEnd: { ends.put($0) })
            stream.start()
            return stream
        }

        /// Opens a stream at the LAN address and returns how it ended.
        func failAtLAN(address: GatewayServerAddress? = nil) async throws -> GatewayStreamEnded {
            let stream = open(address: address)
            try #require(await lan.openedStreams.next()).stream.finish(throwing: GatewayRelayTests.refused)
            let ended = try #require(await ends.next())
            stream.close()
            return ended
        }
    }

    /// A send that was on its way when the stream closed can still go through.
    @Test func aStreamThatClosedConfirmsNothing() async throws {
        let moved = try MovedAway()
        let stream = moved.open()
        let opened = try #require(await moved.lan.openedStreams.next()).stream
        #expect(await stream.flushed() == false, "nothing was sent")
        let results = AsyncMailbox<Bool>()
        opened.sendResults = results
        stream.send(StreamFrame.input(Data("answer".utf8)).encoded())
        #expect(await opened.sent.next() == .input(Data("answer".utf8)))
        stream.close()
        results.put(true)
        #expect(await stream.flushed() == false)
    }

    @Test func aFailedStreamLooksForTheServerAtEveryAddress() async throws {
        let moved = try MovedAway()
        let ended = try await moved.failAtLAN()
        #expect(ended.terminal?.id == "t1")
        guard case .failed(.transport(NSURLErrorDomain, NSURLErrorCannotConnectToHost, _)) = ended.reason else {
            Issue.record("expected the stream's own error, got \(ended.reason)")
            return
        }
        #expect(moved.tail.calls == [.terminals([:])])
    }

    @Test func theNextStreamUsesTheAddressThatAnswered() async throws {
        let moved = try MovedAway()
        _ = try await moved.failAtLAN()
        let next = moved.open()
        #expect(await moved.tail.openedStreams.next()?.terminalID == "t1")
        #expect(moved.lan.openedStreams.buffered.isEmpty)
        next.close()
    }

    @Test func aTargetWithItsOwnAddressStaysOnIt() async throws {
        let moved = try MovedAway()
        let ended = try await moved.failAtLAN(address: GatewayRelayTests.lan)
        #expect(ended.terminal == nil)
        guard case .failed(.transport) = ended.reason else {
            Issue.record("expected a transport failure, got \(ended.reason)")
            return
        }
        #expect(!moved.servers.attempts.contains(GatewayRelayTests.tail.host))
    }

    @Test func noAddressAnsweringIsATransportFailure() async throws {
        let moved = try MovedAway()
        moved.tail.fail(with: GatewayRelayTests.refused)
        let ended = try await moved.failAtLAN()
        #expect(ended.terminal == nil)
        guard case .failed(let error) = ended.reason else {
            Issue.record("expected a failure, got \(ended.reason)")
            return
        }
        #expect(RemoteTerminalBridge.isNetworkFailure(error))
        #expect(moved.tail.calls == [.terminals([:])])
    }

    @Test func anUnpairingBeforeTheReplayEndsIsReported() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        harness.fake.fail(with: URLError(.networkConnectionLost))
        attached.opened.stream.finish(throwing: BelfryStreamEnd.policy(reason: BelfryCloseReason.deviceUnpaired))
        guard case (.failed(let error), nil)? = await ended(attached.events) else {
            Issue.record("expected a failure")
            harness.client.stop()
            return
        }
        #expect(error.isUnpairedClose)
        harness.client.stop()
    }

    // MARK: - A server that refuses this Mac's certificate (#1290)

    @Test func aStreamRefusedTwiceEndsAsRefusedDevice() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        harness.fake.fail(with: GatewayRelayTests.deviceRefusal)
        attached.opened.stream.finish(throwing: GatewayRelayTests.deviceRefusal)
        try await harness.passConfirmPause()
        let end = try #require(await ended(attached.events))
        #expect(end.0 == .failed(GatewayCallCodingFixtures.deviceRefused()))
        #expect(end.1 == nil)
        #expect(harness.fake.calls == [.terminals([:]), .info])
        harness.client.stop()
    }

    @Test func aStreamRefusedOnceEndsWithItsTerminal() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        harness.fake.list = [TerminalInfo(id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 1_800_000_000), columns: 80, rows: 24)]
        attached.opened.stream.finish(throwing: GatewayRelayTests.deviceRefusal)
        let end = try #require(await ended(attached.events))
        #expect(end.0 == .failed(GatewayCallError(URLError(.networkConnectionLost))))
        #expect(end.1?.id == "t1")
        harness.client.stop()
    }

    /// Belfry says so only for a handshake, but no end of a live stream may read as one.
    @Test func theEndOfALiveStreamIsNeverARefusal() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.replayEnd)
        #expect(await attached.events.next() == .frame(.replayEnd))
        harness.fake.fail(with: GatewayRelayTests.deviceRefusal)
        attached.opened.stream.finish(throwing: GatewayRelayTests.deviceRefusal)
        #expect(await ended(attached.events)?.0 == .failed(GatewayCallError(URLError(.networkConnectionLost))))
        #expect(harness.fake.calls.isEmpty)
        harness.client.stop()
    }

    /// The Mac slept, was unpaired meanwhile, and its old connection leads nowhere (#0921): the
    /// refusal elsewhere ends the stream as a lost one, and the next try says why.
    @Test func aSilentStreamOfAnUnpairedMacIsGivenUp() async throws {
        let moved = try MovedAway()
        moved.lan.fail(with: GatewayRelayTests.deviceRefusal)
        moved.tail.gate(FakeBelfryServer.silence)
        async let silent = silentStream(moved)
        // The search's bound, the first address's head start, and the pause.
        try #require(await moved.clock.waitForSleepers(3))
        await moved.clock.advance(by: GatewayRelay.confirmPause)
        let (stream, _) = try await silent
        await moved.livenessClock.advance(by: .seconds(5))
        #expect(await moved.ends.next()?.reason == .failed(GatewayCallError(URLError(.timedOut))))
        stream.close()
    }

    // MARK: - An address that gets no answer (#1121)

    @Test func aStreamOpensAtTheAddressThatAnswers() async throws {
        let moved = try MovedAway(lanAnswered: false)
        moved.lan.gate(FakeBelfryServer.silence)
        let stream = moved.open()
        try #require(await moved.clock.waitForSleepers(2))
        await moved.clock.advance(by: .seconds(1))
        #expect(await moved.tail.openedStreams.next()?.terminalID == "t1")
        #expect(moved.lan.openedStreams.buffered.isEmpty)
        #expect(moved.lan.calls == [.info])
        stream.close()
    }

    /// The app gave up on it, say after a network change (#1279).
    @Test func anAddressThatSaidNothingUntilTheAppGaveUpIsNotTriedAgain() async throws {
        let moved = try MovedAway()
        let silent = moved.open()
        try #require(await moved.lan.openedStreams.next() != nil)
        silent.close()
        let next = moved.open()
        #expect(await moved.tail.openedStreams.next()?.terminalID == "t1")
        #expect(moved.lan.openedStreams.buffered.isEmpty)
        next.close()
    }

    @Test func closingAStreamThatWasAnsweredKeepsItsAddress() async throws {
        let moved = try MovedAway()
        let stream = moved.open()
        try #require(await moved.lan.openedStreams.next()).stream.yield(.replayEnd)
        try #require(await moved.delivered.next() != nil)
        stream.close()
        #expect(!moved.relay.needsSearch(GatewayServerTarget(pin: GatewayRelayTests.pin.hex)))
    }

    /// The server is there, whatever it says.
    @Test func aStreamOpensAtAnAddressThatRefusedTheSearch() async throws {
        let moved = try MovedAway(lanAnswered: false)
        moved.tail.fail(with: BelfryClientError.http(status: 409, message: "not permitted"))
        let stream = moved.open()
        #expect(await moved.tail.openedStreams.next()?.terminalID == "t1")
        #expect(moved.lan.openedStreams.buffered.isEmpty)
        stream.close()
    }

    @Test func closingDuringTheSearchOpensNothing() async throws {
        let moved = try MovedAway(lanAnswered: false)
        moved.lan.gate(FakeBelfryServer.silence)
        let stream = moved.open()
        try #require(await moved.lan.entered.next() == FakeBelfryServer.silence)
        let pump = try #require(stream.pumpTask)
        stream.close()
        #expect(await moved.lan.cancelled.next() == FakeBelfryServer.silence)
        await pump.value
        #expect(moved.lan.openedStreams.buffered.isEmpty)
        #expect(moved.tail.openedStreams.buffered.isEmpty)
        #expect(moved.ends.buffered.isEmpty)
    }

    @Test func noAnswerEndsTheStreamAsATransportFailure() async throws {
        let moved = try MovedAway(lanAnswered: false)
        moved.lan.gate(FakeBelfryServer.silence)
        moved.tail.gate(FakeBelfryServer.silence)
        let stream = moved.open()
        try #require(await moved.clock.waitForSleepers(2))
        await moved.clock.advance(by: .seconds(1))
        #expect(await moved.tail.entered.next() == FakeBelfryServer.silence)
        await moved.clock.advance(by: .seconds(14))
        guard case .failed(let error)? = await moved.ends.next()?.reason else {
            Issue.record("expected a failure")
            return
        }
        #expect(error == GatewayCallError(URLError(.timedOut)))
        #expect(RemoteTerminalBridge.isNetworkFailure(error))
        #expect(moved.lan.openedStreams.buffered.isEmpty)
        #expect(moved.tail.openedStreams.buffered.isEmpty)
        stream.close()
    }

    @Test func failureAfterReplayEndIsFailed() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.replayEnd)
        attached.opened.stream.finish(throwing: URLError(.networkConnectionLost))
        guard case (.failed(.transport), nil)? = await ended(attached.events) else {
            Issue.record("expected a transport failure")
            return
        }
        harness.client.stop()
    }

    @Test func permissionsChangedAfterReplayEndIsARetryableTransportFailure() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.replayEnd)
        attached.opened.stream.finish(throwing: BelfryStreamEnd.permissionsChanged(reason: BelfryCloseReason.permissionsChanged))
        guard case (.failed(let error), nil)? = await ended(attached.events),
              case .transport(let domain, let code, _) = error else {
            Issue.record("expected a transport failure")
            harness.client.stop()
            return
        }
        #expect(domain == "BelfryStream")
        #expect(code == BelfryCloseCode.permissionsChanged)
        #expect(RemoteStopReason.classify(.failed(error)) == .retry)
        harness.client.stop()
    }

    @Test func cleanFinishAfterExitIsFinished() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.replayEnd, .exited(code: 1, runtimeMilliseconds: 5))
        attached.opened.stream.finish(throwing: URLError(.networkConnectionLost))
        #expect(await attached.events.next(where: { if case .frame(.exited) = $0 { true } else { false } }) == .frame(.exited(code: 1, runtimeMilliseconds: 5)))
        #expect(await ended(attached.events)?.0 == .finished)
        harness.client.stop()
    }

    @Test func notPairedTargetEndsAtOnce() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let events = AsyncMailbox<GatewayStreamEvent>()
        _ = harness.client.openStream(target: GatewayServerTarget(pin: "ff00"), terminalID: "t1", role: .controller) { events.put($0) }
        guard case (.failed(.notPaired), _)? = await ended(events) else {
            Issue.record("expected notPaired")
            return
        }
        #expect(harness.fake.openedStreams.buffered.isEmpty)
        harness.client.stop()
    }

    @Test func removingTheServerEndsItsStreamsAsNotPaired() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        _ = try await harness.call(.remove(pin: RelayHarness.target.pin)).get()
        #expect(await attached.opened.stream.closed.next() == true)
        guard case (.failed(.notPaired), _)? = await ended(attached.events) else {
            Issue.record("expected notPaired")
            return
        }
        harness.client.stop()
    }

    @Test func replayEndRecordsSuccess() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.replayEnd)
        #expect(await attached.events.next() == .frame(.replayEnd))
        #expect(try harness.folder.store().server(pinHex: RelayHarness.serverPin.hex)?.lastConnectedAt == RelayHarness.now)
        harness.client.stop()
    }

    /// The app side here is a raw peer that stops reading after the hello.
    @Test func slowAppPausesThePull() async throws {
        let paused = AsyncMailbox<UInt64>()
        let harness = try RelayHarness(writerHighWater: 64 * 1024, writerLowWater: 16 * 1024, onStreamPaused: { paused.put($0) })
        let (serviceFD, peerFD) = GatewaySocketPair.make()
        harness.service.addClient(fd: serviceFD)
        func write(_ message: GatewayMessage) {
            let data = message.encoded()
            _ = data.withUnsafeBytes { Darwin.write(peerFD, $0.baseAddress, $0.count) }
        }
        write(.hello(GatewayHello(protocolVersion: GatewayProtocolVersion.current, clientKind: "test")))
        write(.streamOpen(GatewayStreamOpen(streamID: 5, target: RelayHarness.target, terminalID: "t1", role: .controller)))
        let opened = try #require(await harness.fake.openedStreams.next())
        let chunk = StreamFrame.output(Data(repeating: 0x41, count: 128 * 1024))
        for _ in 0..<64 { opened.stream.yield(chunk) }
        #expect(await paused.next() == 5)
        // The pump is parked on the writer: its pull count is fixed while the app doesn't read.
        let pullsAtPause = opened.stream.pulls.buffered.last ?? 0
        let peer = RawGatewayPeer(fd: peerFD)
        let resumed = await opened.stream.pulls.next(where: { $0 > pullsAtPause })
        #expect(resumed != nil)
        #expect(await peer.messages.next(where: { if case .streamData = $0 { true } else { false } }) != nil)
        opened.stream.close()
        peer.close()
    }

    // MARK: - A server that stops answering (#0921)

    /// A live stream to `moved`'s LAN address, whose pings get no answer.
    private func silentStream(_ moved: MovedAway) async throws -> (GatewayStreamRelay, FakeBelfryStream) {
        let stream = moved.open()
        let belfry = try #require(await moved.lan.openedStreams.next()).stream
        belfry.pinger.hold()
        belfry.yield(.replayEnd)
        // The second pull comes after the replay's end was handled.
        #expect(await belfry.pulls.next(where: { $0 == 2 }) == 2)
        try #require(await moved.livenessClock.waitForSleepers(1))
        await moved.livenessClock.advance(by: .seconds(15))
        #expect(await belfry.pinger.pings.next() == 1)
        try #require(await moved.livenessClock.waitForSleepers(1))
        await moved.livenessClock.advance(by: .seconds(5))
        #expect(await moved.silences.next() == true)
        await moved.liveness.serverTask(GatewayRelayTests.pin.hex)?.value
        try #require(await moved.livenessClock.waitForSleepers(1))
        return (stream, belfry)
    }

    /// Dead at the LAN address, while the server answers at the other one.
    @Test func aSilentEndKeepsTheAddressThatAnswered() async throws {
        let moved = try MovedAway()
        let (_, belfry) = try await silentStream(moved)
        await moved.livenessClock.advance(by: .seconds(5))
        #expect(await moved.ends.next()?.reason == .failed(GatewayCallError(URLError(.timedOut))))
        #expect(await belfry.closed.next() == true)
        #expect(moved.lan.calls == [.info])
        #expect(moved.tail.calls == [.info])
        #expect(!moved.relay.needsSearch(GatewayServerTarget(pin: GatewayRelayTests.pin.hex)))
        let next = moved.open()
        #expect(await moved.tail.openedStreams.next()?.terminalID == "t1")
        next.close()
    }

    @Test func theLateAnswerOfAnEndedStreamChangesNothing() async throws {
        let moved = try MovedAway()
        let (stream, belfry) = try await silentStream(moved)
        let pump = try #require(stream.pumpTask)
        await moved.livenessClock.advance(by: .seconds(5))
        try #require(await moved.ends.next() != nil)
        belfry.pinger.answer()
        belfry.yield(.output(Data("late".utf8)))
        await pump.value
        #expect(moved.silences.buffered.isEmpty)
        #expect(moved.ends.buffered.isEmpty)
        #expect(moved.livenessClock.pendingCount == 0)
        #expect(!moved.relay.needsSearch(GatewayServerTarget(pin: GatewayRelayTests.pin.hex)))
    }

    /// Nothing answers anywhere: the same stream goes on when the server does.
    @Test func aFrozenServersStreamGoesOn() async throws {
        let moved = try MovedAway()
        moved.tail.fail(with: GatewayRelayTests.refused)
        let (stream, belfry) = try await silentStream(moved)
        stream.send(StreamFrame.sequencedInput(seq: 1, Data("ls".utf8)).encoded())
        for _ in 0..<60 {
            await moved.livenessClock.advance(by: .seconds(1))
            try #require(await moved.livenessClock.waitForSleepers(1))
        }
        #expect(moved.ends.buffered.isEmpty)
        belfry.pinger.answer()
        #expect(await moved.silences.next() == false)
        #expect(await belfry.sent.next() == .sequencedInput(seq: 1, Data("ls".utf8)))
        #expect(belfry.sent.buffered.isEmpty)
        #expect(belfry.closed.buffered.isEmpty)
        stream.close()
    }

    /// A stream to `moved`'s LAN address, in the middle of its replay, whose pings get no answer.
    private func replayingStream(_ moved: MovedAway) async throws -> (GatewayStreamRelay, FakeBelfryStream) {
        let stream = moved.open()
        let belfry = try #require(await moved.lan.openedStreams.next()).stream
        belfry.pinger.hold()
        belfry.yield(.replay(Data("a".utf8)))
        // The second pull comes after the first frame was handled.
        #expect(await belfry.pulls.next(where: { $0 == 2 }) == 2)
        return (stream, belfry)
    }

    /// Belfry's server ends a stream that it hears nothing from for 30 s (#1353).
    @Test func theServerHearsFromAStreamDuringALongReplay() async throws {
        let moved = try MovedAway()
        let (stream, belfry) = try await replayingStream(moved)
        for round in 1...8 {
            // In steps, since a timer that comes late would give the stream its time again.
            for _ in 0..<3 {
                try #require(await moved.livenessClock.waitForSleepers(1))
                await moved.livenessClock.advance(by: .seconds(5))
            }
            try #require(await belfry.pinger.pings.next() == round)
        }
        #expect(moved.silences.buffered.isEmpty)
        #expect(moved.ends.buffered.isEmpty)
        #expect(belfry.closed.buffered.isEmpty)
        #expect(moved.lan.calls.isEmpty)
        #expect(moved.tail.calls.isEmpty)
        stream.close()
    }

    /// Also when the first frame takes long: many streams share a slow link, or the server is slow
    /// to start.
    @Test func theServerHearsFromAStreamBeforeItsFirstFrame() async throws {
        let moved = try MovedAway()
        let stream = moved.open()
        let belfry = try #require(await moved.lan.openedStreams.next()).stream
        belfry.pinger.hold()
        for round in 1...3 {
            for _ in 0..<3 {
                try #require(await moved.livenessClock.waitForSleepers(1))
                await moved.livenessClock.advance(by: .seconds(5))
            }
            try #require(await belfry.pinger.pings.next() == round)
        }
        #expect(moved.silences.buffered.isEmpty)
        #expect(moved.ends.buffered.isEmpty)
        #expect(belfry.closed.buffered.isEmpty)
        stream.close()
        #expect(moved.liveness.timerDue == nil)
    }

    /// The round that began during the replay goes on, and from then on a missing pong counts.
    @Test func theWatchBeginsWhenTheReplayEnds() async throws {
        let moved = try MovedAway()
        let (stream, belfry) = try await replayingStream(moved)
        try #require(await moved.livenessClock.waitForSleepers(1))
        await moved.livenessClock.advance(by: .seconds(15))
        #expect(await belfry.pinger.pings.next() == 1)
        try #require(await moved.livenessClock.waitForSleepers(1))
        await moved.livenessClock.advance(by: .seconds(10))
        #expect(moved.silences.buffered.isEmpty)
        belfry.yield(.replayEnd)
        #expect(await belfry.pulls.next(where: { $0 == 3 }) == 3)
        try #require(await moved.livenessClock.waitForSleepers(1))
        await moved.livenessClock.advance(by: .seconds(5))
        #expect(await belfry.pinger.pings.next() == 2)
        #expect(moved.silences.buffered.isEmpty)
        try #require(await moved.livenessClock.waitForSleepers(1))
        await moved.livenessClock.advance(by: .seconds(5))
        #expect(await moved.silences.next() == true)
        #expect(belfry.pinger.pings.buffered.isEmpty)
        stream.close()
        #expect(moved.liveness.timerDue == nil)
    }

    @Test(arguments: [true, false]) func aStreamThatEndedDuringItsReplayIsNotPinged(closedByTheApp: Bool) async throws {
        let moved = try MovedAway()
        let (stream, belfry) = try await replayingStream(moved)
        try #require(await moved.livenessClock.waitForSleepers(1))
        await moved.livenessClock.advance(by: .seconds(15))
        #expect(await belfry.pinger.pings.next() == 1)
        try #require(await moved.livenessClock.waitForSleepers(1))
        if closedByTheApp {
            stream.close()
        } else {
            belfry.finish(throwing: GatewayRelayTests.refused)
            try #require(await moved.ends.next() != nil)
        }
        #expect(moved.liveness.timerDue == nil)
        #expect(moved.livenessClock.pendingCount == 0)
        await moved.livenessClock.advance(by: .seconds(60))
        #expect(belfry.pinger.count == 1)
    }

    /// Lets `seconds` pass for the questions, once their timer is set.
    private func pass(_ harness: RelayHarness, _ seconds: Int) async throws {
        try #require(await harness.livenessClock.waitForSleepers(1))
        await harness.livenessClock.advance(by: .seconds(seconds))
    }

    @Test func theAppHearsOfASilenceAndOfItsEnd() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.pinger.hold()
        attached.opened.stream.yield(.replayEnd)
        #expect(await attached.events.next() == .frame(.replayEnd))
        // The second pull comes after the replay's end was handled.
        #expect(await attached.opened.stream.pulls.next(where: { $0 == 2 }) == 2)
        // Typing asks at once.
        try #require(await harness.livenessClock.waitForSleepers(1))
        attached.handle.send(.sequencedInput(seq: 1, Data("l".utf8)))
        #expect(await attached.opened.stream.pinger.pings.next() == 1)
        try await pass(harness, 5)
        #expect(await attached.events.next() == .silence(true))
        attached.opened.stream.pinger.answer()
        #expect(await attached.events.next() == .silence(false))
        #expect(attached.events.buffered.isEmpty)
        harness.client.stop()
    }

    @Test func aNetworkChangeAsksAtOnce() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.replayEnd)
        #expect(await attached.events.next() == .frame(.replayEnd))
        // The second pull comes after the replay's end was handled.
        #expect(await attached.opened.stream.pulls.next(where: { $0 == 2 }) == 2)
        try #require(await harness.livenessClock.waitForSleepers(1))
        _ = try await harness.call(.networkChanged(online: false)).get()
        #expect(harness.livenessClock.pendingCount == 0)
        _ = try await harness.call(.networkChanged(online: true)).get()
        #expect(await attached.opened.stream.pinger.pings.next() == 1)
        harness.client.stop()
    }

    /// It would close the connection on it. It still gets the end of a dead stream.
    @Test func anOlderAppIsNeverSentTheMessage() async throws {
        let harness = try RelayHarness()
        let (serviceFD, peerFD) = GatewaySocketPair.make()
        harness.service.addClient(fd: serviceFD)
        let peer = RawGatewayPeer(fd: peerFD)
        peer.send(.hello(GatewayHello(protocolVersion: GatewayProtocolVersion.current, clientKind: "test")))
        peer.send(.streamOpen(GatewayStreamOpen(streamID: 5, target: RelayHarness.target, terminalID: "t1", role: .controller)))
        let opened = try #require(await harness.fake.openedStreams.next())
        opened.stream.pinger.hold()
        opened.stream.yield(.replayEnd)
        // The second pull comes after the replay's end was handled.
        #expect(await opened.stream.pulls.next(where: { $0 == 2 }) == 2)
        harness.fake.gate(FakeBelfryServer.infoGate)
        for seconds in [15, 5] { try await pass(harness, seconds) }
        // The question elsewhere shows that the stream counts as silent.
        #expect(await harness.fake.entered.next() == FakeBelfryServer.infoGate)
        let question = harness.service.liveness.serverTask(RelayHarness.serverPin.hex)
        harness.fake.release(FakeBelfryServer.infoGate)
        await question?.value
        try await pass(harness, 5)
        var seen: [GatewayMessageType] = []
        while let message = await peer.messages.next() {
            seen.append(message.type)
            if message.type == .streamEnded { break }
        }
        #expect(seen == [.helloAck, .streamData, .streamEnded])
        peer.close()
    }

    // MARK: - #0846

    @Test func tryAgainLaterBeforeReplayEndsWithoutTheListLookup() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.finish(throwing: BelfryStreamEnd.tryAgainLater(reason: "server restarting"))
        guard case (.failed(let error), nil)? = await ended(attached.events) else {
            Issue.record("expected a failure")
            harness.client.stop()
            return
        }
        #expect(error.isServerRestarting)
        #expect(!harness.fake.calls.contains(.terminals([:])))
        harness.client.stop()
    }

    @Test func detachedAfterReplayEndIsAStopNotARetry() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.replayEnd)
        attached.opened.stream.finish(throwing: BelfryStreamEnd.closed(code: BelfryCloseCode.detached, reason: BelfryCloseReason.detached))
        guard case (.failed(let error), nil)? = await ended(attached.events) else {
            Issue.record("expected a failure")
            harness.client.stop()
            return
        }
        #expect(error.isDetached)
        #expect(RemoteStopReason.classify(.failed(error)) == .stop(.released))
        harness.client.stop()
    }

    @Test func detachedBeforeReplayEndSkipsTheRefusalAndTheListLookup() async throws {
        let harness = try RelayHarness()
        harness.fake.list = [Self.t1]
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.error(BelfryCloseReason.detached))
        attached.opened.stream.finish(throwing: BelfryStreamEnd.closed(code: BelfryCloseCode.detached, reason: BelfryCloseReason.detached))
        guard case (.failed(let error), nil)? = await ended(attached.events) else {
            Issue.record("expected a failure, not a refusal")
            harness.client.stop()
            return
        }
        #expect(error.isDetached)
        #expect(!harness.fake.calls.contains(.terminals([:])))
        harness.client.stop()
    }

    @Test func displacedAfterReplayEndIsAStopNotARetry() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.replayEnd)
        attached.opened.stream.finish(throwing: BelfryStreamEnd.closed(code: BelfryCloseCode.displaced, reason: BelfryCloseReason.displaced))
        guard case (.failed(let error), nil)? = await ended(attached.events) else {
            Issue.record("expected a failure")
            harness.client.stop()
            return
        }
        #expect(error.isDisplaced)
        #expect(RemoteStopReason.classify(.failed(error)) == .stop(.displaced))
        harness.client.stop()
    }

    @Test func displacedBeforeReplayEndSkipsTheRefusalAndTheListLookup() async throws {
        let harness = try RelayHarness()
        harness.fake.list = [Self.t1]
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.error(BelfryCloseReason.displaced))
        attached.opened.stream.finish(throwing: BelfryStreamEnd.closed(code: BelfryCloseCode.displaced, reason: BelfryCloseReason.displaced))
        guard case (.failed(let error), nil)? = await ended(attached.events) else {
            Issue.record("expected a failure, not a refusal")
            harness.client.stop()
            return
        }
        #expect(error.isDisplaced)
        #expect(!harness.fake.calls.contains(.terminals([:])))
        harness.client.stop()
    }

    @Test func tryAgainLaterAfterReplayEndsAsServerRestarting() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness)
        attached.opened.stream.yield(.replayEnd)
        attached.opened.stream.finish(throwing: BelfryStreamEnd.tryAgainLater(reason: "server restarting"))
        guard case (.failed(let error), nil)? = await ended(attached.events) else {
            Issue.record("expected a failure")
            harness.client.stop()
            return
        }
        #expect(RemoteStopReason.classify(.failed(error)) == .reconnectNow)
        harness.client.stop()
    }

    @Test func sinceReachesAServerThatOffersReplayTruncation() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.streamIfUncontrolled, ServerCapability.streamReplayTruncation]
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let attached = try await attach(harness, since: 42)
        #expect(attached.opened.replay == StreamReplayRequest(since: 42))
        let position = ReplayPosition(start: 40, end: 42, truncated: false, droppedBytes: 0)
        attached.opened.stream.yield(.replayPosition(position), .replay(Data("ab".utf8)), .replayEnd)
        #expect(await attached.events.next() == .frame(.replayPosition(position)))
        #expect(await attached.events.next() == .frame(.replay(Data("ab".utf8))))
        harness.client.stop()
    }

    @Test func resumeReachesAServerThatOffersReplayTruncation() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.streamReplayTruncation]
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let attached = try await attach(harness, since: 42, resume: true)
        #expect(attached.opened.replay == StreamReplayRequest(since: 42, resume: true))
        harness.client.stop()
    }

    /// Through the bridge and the app's own channel, as a Tab reconnects.
    @Test func aTabsReconnectAsksForResumeFromWhereItsScreenEnds() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.streamReplayTruncation]
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let states = AsyncMailbox<RemoteTerminalSnapshot>()
        let bridge = RemoteTerminalBridge(
            tabID: UUID(), server: RemoteServerRef(pin: RelayHarness.serverPin.hex, name: "mini"),
            request: .attach(terminalID: "t1", role: .controller), channel: harness.client, clock: TestClock()
        ) { states.put($0) }
        bridge.setSink(RecordingRemoteSink())
        bridge.start()
        bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        let first = try #require(await harness.fake.openedStreams.next())
        first.stream.yield(.replayPosition(ReplayPosition(start: 0, end: 5, truncated: false, droppedBytes: 0)), .replay(Data("hello".utf8)), .replayEnd)
        try #require(await states.next { $0.connection == .live(.controller) } != nil)
        bridge.reattach(role: .controller)
        let second = try #require(await harness.fake.openedStreams.next())
        #expect(second.replay == StreamReplayRequest(since: 5, resume: true))
        bridge.close()
        harness.client.stop()
    }

    @Test func resumeIsDroppedForAServerWithoutTheCapability() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.streamIfUncontrolled]
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let attached = try await attach(harness, since: 42, resume: true)
        #expect(attached.opened.replay == nil)
        harness.client.stop()
    }

    @Test func sinceIsDroppedForAServerWithoutTheCapability() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.streamIfUncontrolled]
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let attached = try await attach(harness, since: 42)
        #expect(attached.opened.replay == nil)
        harness.client.stop()
    }

    @Test func sinceIsDroppedWhileTheServersCapabilitiesAreUnknown() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let attached = try await attach(harness, since: 0)
        #expect(attached.opened.replay == nil)
        harness.client.stop()
    }

    @Test func controllerOpenPassesAcceptsToAServerThatListsOpen1() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.openLink]
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let attached = try await attach(harness, accepts: ["open/1", "show/1"], app: "Batty/1.7.0")
        #expect(attached.opened.advertisement == ClientAdvertisement(accepts: ["open/1"], app: "Batty/1.7.0"))
        harness.client.stop()
    }

    @Test func acceptsAreDroppedForAServerWithoutOpen1() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.streamIfUncontrolled]
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let attached = try await attach(harness, accepts: ["open/1"], app: "Batty/1.7.0")
        #expect(attached.opened.advertisement == nil)
        harness.client.stop()
    }

    @Test func observerOpenSendsNoAccepts() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.openLink]
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let attached = try await attach(harness, role: .observer, accepts: ["open/1"])
        #expect(attached.opened.advertisement == nil)
        harness.client.stop()
    }

    @Test func linkRequestAndReplyRelayBothWays() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.openLink]
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let attached = try await attach(harness, accepts: ["open/1"])
        let request = ClientRequest(id: "r1", token: ClientRequestToken.open, url: "https://example.com/")
        attached.opened.stream.yield(.replayEnd, .clientRequest(request))
        #expect(await attached.events.next() == .frame(.replayEnd))
        #expect(await attached.events.next() == .frame(.clientRequest(request)))
        attached.handle.send(.clientReply(ClientRequestReply(id: "r1", answer: .opened)))
        #expect(await attached.opened.stream.sent.next() == .clientReply(ClientRequestReply(id: "r1", answer: .opened)))
        harness.client.stop()
    }

    // MARK: - Client-defined kinds (#1051)

    private static let batty1 = ["open/1", ChannelLimits.token]

    @Test func aClientTokenNeedsClientRequests() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.openLink, ServerCapability.clientRequests]
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let attached = try await attach(harness, accepts: Self.batty1, app: "Batty/1.7.0")
        #expect(attached.opened.advertisement == ClientAdvertisement(accepts: Self.batty1, app: "Batty/1.7.0"))
        #expect(harness.fake.calls == [.info])
        harness.client.stop()
    }

    @Test func batty1AloneInTheCapabilitiesIsNotEnough() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.openLink, ChannelLimits.token]
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        let attached = try await attach(harness, accepts: Self.batty1)
        #expect(attached.opened.advertisement?.accepts == ["open/1"])
        harness.client.stop()
    }

    @Test func anObserverSendsNoClientTokenAndAsksNothing() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.openLink, ServerCapability.clientRequests]
        try await harness.connect()
        let attached = try await attach(harness, role: .observer, accepts: Self.batty1)
        #expect(attached.opened.advertisement == nil)
        #expect(harness.fake.calls.isEmpty)
        harness.client.stop()
    }

    @Test func requestProceedCancelAndAnswerRelayBothWays() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.clientRequests]
        try await harness.connect()
        let attached = try await attach(harness, accepts: Self.batty1)
        let body = #"{"v":1,"verb":"notify","args":{"title":"\u00e9 \"quoted\""}}"#
        let frames: [StreamFrame] = [
            .clientRequest(ClientRequest(id: "r1", token: ChannelLimits.token, body: body,
                                         requester: ClientRequester(pid: 7, name: "claude", secret: .control), wait: 110)),
            .clientRequest(ClientRequest(id: "r1", token: ChannelLimits.token, proceed: true)),
            .clientRequest(ClientRequest(id: "r1", token: ChannelLimits.token, cancelled: true, reason: .controlMoved)),
        ]
        for frame in frames {
            attached.opened.stream.yield(frame)
            #expect(await attached.events.next() == .frame(frame))
        }
        for reply in [ClientRequestReply(id: "r1", answer: .received), ClientRequestReply(id: "r1", answer: .done, body: body)] {
            attached.handle.send(.clientReply(reply))
            #expect(await attached.opened.stream.sent.next() == .clientReply(reply))
        }
        harness.client.stop()
    }

    @Test func aMissingTokenAsksTheServerOnceBeforeAttaching() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.openLink]
        try await harness.connect()
        _ = try await harness.call(.info(RelayHarness.target)).get()
        // Updated since, which nothing told the gateway.
        harness.fake.serverInfo.capabilities = [ServerCapability.openLink, ServerCapability.clientRequests]
        let first = try await attach(harness, accepts: Self.batty1)
        #expect(first.opened.advertisement?.accepts == Self.batty1)
        #expect(harness.fake.calls == [.info, .info])
        let second = try await attach(harness, accepts: Self.batty1)
        #expect(second.opened.advertisement?.accepts == Self.batty1)
        #expect(harness.fake.calls == [.info, .info])
        harness.client.stop()
    }

    @Test func anOldServerIsAskedAtMostEveryTenMinutes() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.openLink]
        try await harness.connect()
        for _ in 0..<3 {
            let attached = try await attach(harness, accepts: Self.batty1)
            #expect(attached.opened.advertisement?.accepts == ["open/1"])
        }
        #expect(harness.fake.calls == [.info])
        harness.client.stop()

        let asks = GatewayCapabilityAsks(clock: TestClock())
        let start = RelayHarness.now
        func asksServer(_ pin: String, at time: Date) async -> Bool {
            guard let ask = asks.ask(pin: pin, at: time, {}) else { return false }
            await ask.value
            return true
        }
        #expect(await asksServer("a", at: start))
        #expect(await !asksServer("a", at: start + 599))
        #expect(await asksServer("b", at: start + 599))
        #expect(await asksServer("a", at: start + 600))
        #expect(await asksServer("a", at: start))
    }

    /// As when a Project opens several Tabs on a server that was just updated.
    @Test func tabsThatAttachTogetherWaitForOneAsk() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = [ServerCapability.openLink, ServerCapability.clientRequests]
        harness.fake.gate(FakeBelfryServer.infoGate)
        try await harness.connect()
        let handles = (0..<3).map { index in
            harness.client.openStream(target: RelayHarness.target, terminalID: "t\(index)", role: .controller, accepts: Self.batty1) { _ in }
        }
        #expect(await harness.fake.entered.next() == FakeBelfryServer.infoGate)
        // Closing the Tab that asked first leaves the others their answer.
        handles[0].close()
        harness.fake.release(FakeBelfryServer.infoGate)
        for _ in 1..<3 {
            let opened = try #require(await harness.fake.openedStreams.next(where: { $0.terminalID != "t0" }))
            #expect(opened.advertisement?.accepts == Self.batty1)
        }
        #expect(harness.fake.calls == [.info])
        harness.client.stop()
    }

    /// With the channel off the app wants only `open/1`, and nothing is different.
    @Test func open1AloneNeverAsks() async throws {
        let harness = try RelayHarness()
        harness.fake.serverInfo.capabilities = []
        try await harness.connect()
        let attached = try await attach(harness, accepts: ["open/1"])
        #expect(attached.opened.advertisement == nil)
        #expect(harness.fake.calls.isEmpty)
        harness.client.stop()
    }

    @Test func aFailedAskStillAttaches() async throws {
        let harness = try RelayHarness()
        harness.fake.fail(with: BelfryClientError.http(status: 500, message: "no"))
        try await harness.connect()
        let attached = try await attach(harness, accepts: Self.batty1)
        #expect(attached.opened.advertisement == nil)
        #expect(harness.fake.calls == [.info])
        harness.client.stop()
    }

    @Test func aServerThatDoesNotAnswerTheAskIsAttachedAfterFiveSeconds() async throws {
        let clock = TestClock()
        let harness = try RelayHarness(dataClock: clock)
        harness.fake.gate(FakeBelfryServer.infoGate)
        try await harness.connect()
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = harness.client.openStream(target: RelayHarness.target, terminalID: "t1", role: .controller, accepts: Self.batty1) { events.put($0) }
        #expect(await harness.fake.entered.next() == FakeBelfryServer.infoGate)
        #expect(await clock.waitForSleepers(1))
        #expect(harness.fake.openedStreams.buffered.isEmpty)
        // Kept until there is a stream to send it on.
        handle.send(.input(Data("early".utf8)))
        await clock.advance(by: .seconds(5))
        let opened = try #require(await harness.fake.openedStreams.next())
        #expect(opened.advertisement == nil)
        #expect(await opened.stream.sent.next() == .input(Data("early".utf8)))
        harness.client.stop()
    }

    @Test func closingDuringTheAskOpensNothing() async throws {
        let harness = try RelayHarness()
        harness.fake.gate(FakeBelfryServer.infoGate)
        try await harness.connect()
        let handle = harness.client.openStream(target: RelayHarness.target, terminalID: "t1", role: .controller, accepts: Self.batty1) { _ in }
        #expect(await harness.fake.entered.next() == FakeBelfryServer.infoGate)
        handle.close()
        harness.fake.release(FakeBelfryServer.infoGate)
        // A stream opened after it is the first one the server sees.
        let next = try await attach(harness, target: RelayHarness.target, role: .observer)
        #expect(next.opened.role == .observer)
        harness.client.stop()
    }
}
