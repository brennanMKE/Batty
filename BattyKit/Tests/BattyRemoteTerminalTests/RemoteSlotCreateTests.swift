// RemoteSlotCreateTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import os
import Testing

/// Holds the first create until the test answers it or its caller is
/// cancelled, which `GatewayClient.call` answers with "cancelled". Every
/// other call, later creates included, goes to `inner` at once.
nonisolated final class HeldCreateChannel: RemoteGatewayChannel, @unchecked Sendable {
    let inner = FakeRemoteChannel()
    let createStarted = AsyncMailbox<Int>()
    private let lock = NSLock()
    private var creates = 0
    private let answers: AsyncStream<Result<GatewayReply, GatewayCallError>>
    private let answering: AsyncStream<Result<GatewayReply, GatewayCallError>>.Continuation

    init() { (answers, answering) = AsyncStream.makeStream() }

    var createCount: Int { lock.withLock { creates } }
    func answer(_ result: Result<GatewayReply, GatewayCallError>) { answering.yield(result) }

    func awaitConnected() async -> GatewayClient.Status { await inner.awaitConnected() }

    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, since: UInt64?, advertisement: ClientAdvertisement?, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle {
        inner.openRemoteStream(target: target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, advertisement: advertisement, events: events)
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        guard case .create = call else { return try await inner.call(call) }
        let number = lock.withLock { () -> Int in
            creates += 1
            return creates
        }
        createStarted.put(number)
        guard number == 1 else { return try await inner.call(call) }
        for await result in answers {
            switch result {
            case .success(let reply): return reply
            case .failure(let error): throw error
            }
        }
        throw .gatewayUnavailable(reason: "cancelled")
    }
}

/// Holds the first device call of a slot's lookup the same way.
nonisolated final class HeldLookupChannel: RemoteGatewayChannel, @unchecked Sendable {
    let inner = FakeRemoteChannel()
    let lookupStarted = AsyncMailbox<Bool>()
    /// The first lookup was told that it is cancelled.
    let lookupCancelled = AsyncMailbox<Bool>()
    /// Lets the cancelled lookup fail, after a newer one is under way.
    let letFail = AsyncMailbox<Bool>()
    private let lock = NSLock()
    private var lookups = 0

    func awaitConnected() async -> GatewayClient.Status { await inner.awaitConnected() }

    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, since: UInt64?, advertisement: ClientAdvertisement?, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle {
        inner.openRemoteStream(target: target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, advertisement: advertisement, events: events)
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        guard case .device = call, lock.withLock({ lookups += 1; return lookups == 1 }) else { return try await inner.call(call) }
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        lookupStarted.put(true)
        for await _ in stream {}
        continuation.finish()
        lookupCancelled.put(true)
        _ = await letFail.next()
        throw .gatewayUnavailable(reason: "cancelled")
    }
}

/// A Project slot's create that is interrupted, or gets no answer (#1116).
nonisolated struct RemoteSlotCreateTests {
    typealias Fixtures = RemoteTerminalBridgeTests

    static let unavailable = GatewayClient.Status.unavailable("x")
    static var connected: GatewayClient.Status {
        .connected(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelFixtures.readyKey))
    }

    final class Harness: @unchecked Sendable {
        let channel = HeldCreateChannel()
        let clock = TestClock()
        let states = AsyncMailbox<RemoteTerminalSnapshot>()
        let controls = RemoteControlRegistry()
        let bridge: RemoteTerminalBridge

        init(request: RemoteTerminalRequest = .projectSlot(Fixtures.slot)) {
            let states = states
            bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: request, channel: channel, clock: clock, controls: controls, clientName: "batty") { states.put($0) }
            bridge.setSink(RecordingRemoteSink())
            serve([])
        }

        /// The terminals the server lists; a create that isn't held makes `new2`.
        func serve(_ list: [TerminalInfo], capabilities: [String]? = nil) {
            let made = OSAllocatedUnfairLock<[TerminalInfo]>(initialState: [])
            channel.inner.reply { call in
                switch call {
                case .device: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Fixtures.myKey, permissions: ["controlOwn"])))
                case .terminals: .success(.terminals(list + made.withLock { $0 }))
                case .create:
                    made.withLock {
                        $0 = [Fixtures.slotInfo("new2")]
                        return .success(.created($0[0], usage: nil))
                    }
                case .info: capabilities.map { .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: RemoteTerminalBridgeFixtures.server.pin, capabilities: $0))) } ?? .success(.done)
                default: .success(.done)
                }
            }
        }

        func start() {
            bridge.start()
            bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        }

        /// Until the first create is on its way.
        func startToCreate() async throws {
            start()
            try #require(await channel.createStarted.next() == 1)
        }

        /// As when a Project opens before Wi-Fi is up: offline, then the
        /// network is back and the create on its way.
        func startOfflineToCreate() async throws {
            channel.inner.setStatus(unavailable)
            bridge.networkUnavailable()
            start()
            try #require(await states.next { $0.connection == .unreachable } != nil)
            channel.inner.setStatus(connected)
            bridge.networkAvailable(trigger: .wake)
            try #require(await channel.createStarted.next() == 1)
            #expect(bridge.snapshot.connection == .reconnecting(attempt: 0))
        }

        /// Another Tab here, on the same server.
        func otherTab(_ request: RemoteTerminalRequest = .projectSlot(Fixtures.slot), channel: (any RemoteGatewayChannel)? = nil) -> RemoteTerminalBridge {
            let other = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: request, channel: channel ?? self.channel, clock: TestClock(), controls: controls, clientName: "batty")
            other.setSink(RecordingRemoteSink())
            other.start()
            other.handleResize(RemoteTerminalBridgeFixtures.grid)
            return other
        }

        /// The first create fails, and the Tab waits to look again.
        func loseCreate(_ error: GatewayCallError) async throws {
            try await startToCreate()
            channel.answer(.failure(error))
            try #require(await states.next { $0.connection != .connecting }?.connection == .reconnecting(attempt: 1))
            try #require(await clock.waitForSleepers(1))
        }

        /// The Tab looks again and attaches as controller to `id`, taking it
        /// for a running terminal, so nobody types the slot's command there.
        /// `marked`: it may be the slot's new one, and the Tab says so.
        func expectReconnected(to id: String, marked: Bool) async throws {
            await clock.advance(by: .seconds(1))
            let open = try #require(await openedOrStopped())
            #expect(open.terminalID == id)
            #expect(open.role == .controller)
            #expect(bridge.snapshot.slotResolution == .reconnected)
            #expect(bridge.snapshot.isNewTerminalUncertain == marked)
        }

        func answerCreated() { channel.answer(.success(.created(Fixtures.slotInfo("new1"), usage: nil))) }

        /// The next attach, or nil if the Tab stopped or parked instead.
        func openedOrStopped() async -> FakeRemoteChannel.Open? {
            while let snapshot = await states.next() {
                switch snapshot.connection {
                case .stopped, .unreachable: return nil
                default: break
                }
                if snapshot.terminalID != nil { return await channel.inner.opens.next() }
            }
            return nil
        }

        func expectLive(on open: FakeRemoteChannel.Open, _ id: String) {
            #expect(open.terminalID == id)
            #expect(open.role == .controller)
            open.events(.frame(.replayEnd))
            #expect(bridge.snapshot.connection == .live(.controller))
            #expect(bridge.snapshot.terminalID == id)
            #expect(clock.pendingCount == 0)
        }
    }

    @Test func networkEventDuringASlotsCreateStillGetsATerminal() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.startOfflineToCreate()
        harness.bridge.networkAvailable(trigger: .network)
        harness.answerCreated()
        let open = try #require(await harness.openedOrStopped())
        harness.expectLive(on: open, "new1")
        #expect(harness.channel.createCount == 1)
        #expect(harness.channel.inner.opens.buffered.isEmpty)
    }

    @Test func offlineDuringASlotsCreateKeepsItsTerminal() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.startOfflineToCreate()
        harness.bridge.networkUnavailable()
        harness.answerCreated()
        let open = try #require(await harness.openedOrStopped())
        #expect(open.terminalID == "new1")
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.clock.pendingCount == 0)
        harness.bridge.networkAvailable(trigger: .network)
        harness.expectLive(on: try #require(await harness.channel.inner.opens.next()), "new1")
        #expect(harness.channel.createCount == 1)
    }

    @Test func tryAgainDuringASlotsCreateDoesNothing() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.startOfflineToCreate()
        harness.bridge.retryNow()
        harness.answerCreated()
        let open = try #require(await harness.openedOrStopped())
        harness.expectLive(on: open, "new1")
        #expect(harness.channel.createCount == 1)
    }

    @Test(arguments: [RemoteSlotCreateFixtures.noAnswer, .gatewayUnavailable(reason: "closed")])
    func aSlotsCreateWithoutAnAnswerLooksAgainAndFindsItsTerminal(_ error: GatewayCallError) async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.startToCreate()
        harness.serve([Fixtures.slotInfo("new1")], capabilities: RemoteTerminalBridgeFixtures.offered)
        harness.channel.answer(.failure(error))
        let waiting = try #require(await harness.states.next { $0.connection != .connecting })
        #expect(waiting.connection == .reconnecting(attempt: 1))
        // Whoever waits to type the slot's command isn't told yet.
        #expect(waiting.slotResolution == nil)
        try #require(await harness.clock.waitForSleepers(1))
        await harness.clock.advance(by: .seconds(1))
        let open = try #require(await harness.openedOrStopped())
        // Another client may have taken control since the list.
        #expect(open.ifUncontrolled)
        // The terminal is this Tab's own new one, so its command is typed.
        #expect(harness.bridge.snapshot.slotResolution == .created)
        #expect(!harness.bridge.snapshot.isNewTerminalUncertain)
        harness.expectLive(on: open, "new1")
        #expect(harness.channel.createCount == 1)
    }

    /// The create started its terminal, then its connection dropped and the server refused this Mac (#1290).
    @Test func aCreateLostAsARefusalIsStillLookedFor() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.loseCreate(GatewayCallCodingFixtures.deviceRefused())
        harness.serve([Fixtures.slotInfo("new1")], capabilities: RemoteTerminalBridgeFixtures.offered)
        await harness.clock.advance(by: .seconds(1))
        let open = try #require(await harness.openedOrStopped())
        harness.expectLive(on: open, "new1")
        #expect(harness.channel.createCount == 1)
    }

    @Test func aSlotsCreateWithoutAnAnswerCreatesOnceMoreWhenNothingIsThere() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.startToCreate()
        harness.channel.answer(.failure(RemoteSlotCreateFixtures.noAnswer))
        try #require(await harness.states.next { $0.connection != .connecting }?.connection == .reconnecting(attempt: 1))
        #expect(harness.channel.createCount == 1)
        try #require(await harness.clock.waitForSleepers(1))
        await harness.clock.advance(by: .seconds(1))
        let open = try #require(await harness.openedOrStopped())
        #expect(harness.bridge.snapshot.slotResolution == .created)
        harness.expectLive(on: open, "new2")
        #expect(harness.channel.createCount == 2)
        let lists = harness.channel.inner.calls.buffered.filter { if case .terminals = $0 { true } else { false } }
        #expect(lists.count == 3, "before each create, and after the second")
    }

    @Test func aSlotsCreateLostRightAfterNetworkBackDoesNotPark() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.startOfflineToCreate()
        harness.serve([Fixtures.slotInfo("new1")])
        harness.channel.answer(.failure(RemoteSlotCreateFixtures.noAnswer))
        let next = await harness.states.next { $0.connection != .reconnecting(attempt: 0) }
        try #require(next?.connection == .reconnecting(attempt: 1))
        try #require(await harness.clock.waitForSleepers(1))
        await harness.clock.advance(by: .seconds(1))
        harness.expectLive(on: try #require(await harness.openedOrStopped()), "new1")
    }

    @Test func aSlotsCreateLostWhileOfflineWaitsForTheNetwork() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.startToCreate()
        harness.bridge.networkUnavailable()
        harness.serve([Fixtures.slotInfo("new1")])
        harness.channel.answer(.failure(RemoteSlotCreateFixtures.noAnswer))
        try #require(await harness.states.next { $0.connection != .connecting }?.connection == .unreachable)
        #expect(harness.clock.pendingCount == 0)
        harness.bridge.networkAvailable(trigger: .network)
        harness.expectLive(on: try #require(await harness.openedOrStopped()), "new1")
        #expect(harness.channel.createCount == 1)
    }

    /// The network changed again during the create, and that event was left
    /// alone: a drop right after it backs off, since no other event may come.
    @Test func aDropRightAfterASlotsCreateDoesNotPark() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.startOfflineToCreate()
        harness.bridge.networkAvailable(trigger: .network)
        harness.answerCreated()
        let open = try #require(await harness.openedOrStopped())
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 1))
    }

    @Test func aRenameSentWithALostCreateReachesTheTerminalFound() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        harness.bridge.commitDescription("Logs")
        try await harness.startToCreate()
        harness.serve([Fixtures.slotInfo("new1")], capabilities: [ServerCapability.terminalDescription])
        harness.channel.answer(.failure(RemoteSlotCreateFixtures.noAnswer))
        try #require(await harness.states.next { $0.connection != .connecting }?.connection == .reconnecting(attempt: 1))
        try #require(await harness.clock.waitForSleepers(1))
        await harness.clock.advance(by: .seconds(1))
        _ = try #require(await harness.openedOrStopped())
        await harness.bridge.pendingDescriptionUpdate?.value
        let updates = harness.channel.inner.calls.buffered.compactMap { if case .updateDescription(_, let id, let text) = $0 { [id, text] } else { nil } }
        #expect(updates == [["new1", "Logs"]])
    }

    @Test(arguments: [
        GatewayCallError.belfry(.http(status: 403, message: "not permitted")),
        .belfry(.http(status: 409, message: "conflict")),
        .belfry(.http(status: 503, message: "too many terminals")),
    ])
    func aRefusedSlotCreateStillStops(_ error: GatewayCallError) async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.startToCreate()
        harness.channel.answer(.failure(error))
        #expect(await harness.states.next { $0.connection != .connecting }?.connection == .stopped(.createFailed(error)))
        harness.bridge.networkAvailable(trigger: .network)
        harness.bridge.retryNow()
        #expect(harness.bridge.snapshot.connection == .stopped(.createFailed(error)))
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.channel.createCount == 1)
    }

    /// This server can't repeat it safely (`RemoteRepeatedCreateTests` has one
    /// that can), so the Tab only looks for its terminal.
    @Test func aPlainCreateWithoutAnAnswerIsNeverSentAgain() async throws {
        let harness = Harness(request: .create(workingDirectory: "~", command: nil, labels: [:]))
        defer { harness.bridge.close() }
        try await harness.startToCreate()
        harness.bridge.networkUnavailable()
        harness.bridge.networkAvailable(trigger: .network)
        harness.bridge.retryNow()
        harness.channel.answer(.failure(RemoteSlotCreateFixtures.noAnswer))
        try #require(await harness.states.next { $0.connection != .connecting }?.connection == .reconnecting(attempt: 1))
        try #require(await harness.clock.waitForSleepers(1))
        await harness.clock.advance(by: .seconds(1))
        #expect(await harness.states.next { $0.connection != .reconnecting(attempt: 1) }?.connection == .stopped(.createFailed(RemoteSlotCreateFixtures.noAnswer)))
        harness.bridge.networkAvailable(trigger: .network)
        harness.bridge.retryNow()
        #expect(harness.bridge.snapshot.connection == .stopped(.createFailed(RemoteSlotCreateFixtures.noAnswer)))
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.channel.createCount == 1)
    }

    /// A lookup, unlike a create, is replaced; its late failure must not
    /// push the newer one into the backoff.
    @Test func aCancelledLookupDoesNotReplaceTheNewerTry() async throws {
        let channel = HeldLookupChannel()
        let clock = TestClock()
        let states = AsyncMailbox<RemoteTerminalSnapshot>()
        channel.inner.reply { call in
            switch call {
            case .device: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Fixtures.myKey, permissions: ["controlOwn"])))
            case .terminals: .success(.terminals([Fixtures.slotInfo("mine")]))
            default: .success(.done)
            }
        }
        let bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: .projectSlot(Fixtures.slot), channel: channel, clock: clock, clientName: "batty") { states.put($0) }
        defer { bridge.close() }
        bridge.setSink(RecordingRemoteSink())
        channel.inner.setStatus(Self.unavailable)
        bridge.networkUnavailable()
        bridge.start()
        bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        try #require(await states.next { $0.connection == .unreachable } != nil)
        channel.inner.setStatus(Self.connected)
        bridge.networkAvailable(trigger: .wake)
        try #require(await channel.lookupStarted.next() == true)
        let older = try #require(bridge.pendingAttach)
        bridge.networkAvailable(trigger: .network)
        try #require(await channel.lookupCancelled.next() == true)
        let open = try #require(await channel.inner.opens.next())
        channel.letFail.put(true)
        await older.value
        #expect(open.terminalID == "mine")
        #expect(bridge.snapshot.connection == .reconnecting(attempt: 0))
        #expect(clock.pendingCount == 0)
        open.events(.frame(.replayEnd))
        #expect(bridge.snapshot.connection == .live(.controller))
    }

    // MARK: - Whose terminal it finds

    static let refusedConnection = GatewayCallError.transport(domain: NSPOSIXErrorDomain, code: Int(ECONNREFUSED), message: "refused")

    /// Another Tab of the Project makes a terminal while this one waits, may
    /// start any program there, and is closed.
    @Test(arguments: [RemoteSlotCreateFixtures.noAnswer, refusedConnection])
    func anotherTabsTerminalIsNotReportedAsCreated(_ error: GatewayCallError) async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.loseCreate(error)
        let other = harness.otherTab()
        let open = try #require(await harness.channel.inner.opens.next())
        open.events(.frame(.replayEnd))
        #expect(other.snapshot.terminalID == "new2" && other.snapshot.slotResolution == .created)
        harness.serve([Fixtures.slotInfo("new2")])
        other.close()
        try await harness.expectReconnected(to: "new2", marked: error == RemoteSlotCreateFixtures.noAnswer)
    }

    /// The other Tab's create gets no answer either: the terminal could be
    /// from both.
    @Test func aTerminalOfTwoLostCreatesIsNotReportedAsCreated() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.loseCreate(RemoteSlotCreateFixtures.noAnswer)
        let otherChannel = HeldCreateChannel()
        harness.serve([])
        otherChannel.inner.reply { call in
            switch call {
            case .device: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Fixtures.myKey, permissions: ["controlOwn"])))
            case .terminals: .success(.terminals([]))
            default: .success(.done)
            }
        }
        let other = harness.otherTab(channel: otherChannel)
        try #require(await otherChannel.createStarted.next() == 1)
        let create = try #require(other.pendingAttach)
        other.close()
        otherChannel.answer(.failure(RemoteSlotCreateFixtures.noAnswer))
        try #require(await awaitBounded { await create.value })
        harness.serve([Fixtures.slotInfo("new2")])
        try await harness.expectReconnected(to: "new2", marked: true)
    }

    /// The user opened it from the Remote Terminals list and closed that Tab.
    @Test func aTerminalATabHereHadIsNotReportedAsCreated() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.loseCreate(RemoteSlotCreateFixtures.noAnswer)
        harness.serve([Fixtures.slotInfo("new1")])
        let other = harness.otherTab(.attach(terminalID: "new1", role: .controller))
        _ = try #require(await harness.channel.inner.opens.next())
        other.close()
        try await harness.expectReconnected(to: "new1", marked: true)
    }

    @Test func aCreateThatWasNeverSentMadeNoTerminal() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.loseCreate(Self.refusedConnection)
        harness.serve([Fixtures.slotInfo("new1")])
        try await harness.expectReconnected(to: "new1", marked: false)
    }

    /// By what the server says of it, a client used it, or it isn't clear
    /// that this app made it.
    @Test(arguments: ["input", "controlled", "no client"])
    func aTerminalThatMayBeInUseIsNotReportedAsCreated(_ why: String) async throws {
        var info = Fixtures.slotInfo("new1")
        switch why {
        case "input": info.lastInputAt = Date(timeIntervalSince1970: 1)
        case "controlled": info.lastControlledAt = Date(timeIntervalSince1970: 1)
        default: info.client = nil
        }
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.loseCreate(RemoteSlotCreateFixtures.noAnswer)
        harness.serve([info])
        try await harness.expectReconnected(to: "new1", marked: true)
    }

    @Test func anOrdinaryReconnectShowsNoMark() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        harness.serve([Fixtures.slotInfo("mine")])
        harness.start()
        #expect(await harness.openedOrStopped()?.terminalID == "mine")
        #expect(harness.bridge.snapshot.slotResolution == .reconnected)
        #expect(!harness.bridge.snapshot.isNewTerminalUncertain)
    }

    /// Another Mac's, or this Mac's own that another Tab here controls.
    @Test(arguments: [false, true])
    func anObservedTerminalShowsNoMark(heldHere: Bool) async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.loseCreate(RemoteSlotCreateFixtures.noAnswer)
        harness.serve([heldHere ? Fixtures.slotInfo("new1") : Fixtures.slotInfo("theirs", creatorKey: "ffee")])
        let other = heldHere ? harness.otherTab(.attach(terminalID: "new1", role: .controller)) : nil
        defer { other?.close() }
        if heldHere { try #require(await harness.channel.inner.opens.next()?.role == .controller) }
        await harness.clock.advance(by: .seconds(1))
        #expect(await harness.openedOrStopped()?.role == .observer)
        #expect(harness.bridge.snapshot.slotResolution == .observing)
        #expect(!harness.bridge.snapshot.isNewTerminalUncertain)
    }

    /// Another Mac's Tab for the same slot: observed, so nothing is typed.
    @Test func anotherMacsTerminalIsObserved() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.loseCreate(RemoteSlotCreateFixtures.noAnswer)
        harness.serve([Fixtures.slotInfo("theirs", creatorKey: "ffee")])
        await harness.clock.advance(by: .seconds(1))
        let open = try #require(await harness.openedOrStopped())
        #expect(open.role == .observer)
        #expect(harness.bridge.snapshot.slotResolution == .observing)
    }

    /// Another program of this Mac's key copied the slot's labels: observed,
    /// so the slot's command is never typed there.
    @Test func anotherClientsTerminalWithTheSlotsLabelsGetsNoStartupCommand() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.loseCreate(RemoteSlotCreateFixtures.noAnswer)
        harness.serve([Fixtures.slotInfo("theirs", client: "belfry")])
        await harness.clock.advance(by: .seconds(1))
        let open = try #require(await harness.openedOrStopped())
        #expect(open.terminalID == "theirs")
        #expect(open.role == .observer)
        #expect(harness.bridge.snapshot.slotResolution == .observing)
    }

    /// A program in a terminal of this Mac made one with the slot's labels:
    /// the slot makes its own, whatever client the other one names.
    @Test(arguments: ["batty", nil, "belfry"])
    func aTerminalWithAParentAndCopiedLabelsIsNotTheSlots(client: String?) async throws {
        var child = Fixtures.slotInfo("child", client: client)
        child.parent = "t1"
        let harness = Harness()
        defer { harness.bridge.close() }
        harness.serve([child])
        try await harness.startToCreate()
        harness.answerCreated()
        let open = try #require(await harness.openedOrStopped())
        harness.expectLive(on: open, "new1")
        // `.created` is what has the slot's command typed, here and only here.
        #expect(harness.bridge.snapshot.slotResolution == .created)
        #expect(harness.channel.inner.opens.buffered.isEmpty)
    }

    @Test func aLocalTerminalWithCopiedLabelsIsNotTheLostCreates() async throws {
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.loseCreate(RemoteSlotCreateFixtures.noAnswer)
        harness.serve([Fixtures.localSlotInfo("local")])
        await harness.clock.advance(by: .seconds(1))
        let open = try #require(await harness.openedOrStopped())
        #expect(open.terminalID == "new2")
        #expect(open.role == .controller)
    }

    /// Nor is it the terminal of a create whose answer was lost.
    @Test func aTerminalWithAParentIsNotTheLostCreates() async throws {
        var child = Fixtures.slotInfo("child")
        child.parent = "t1"
        let harness = Harness()
        defer { harness.bridge.close() }
        try await harness.loseCreate(RemoteSlotCreateFixtures.noAnswer)
        harness.serve([child])
        await harness.clock.advance(by: .seconds(1))
        let open = try #require(await harness.openedOrStopped())
        #expect(open.terminalID == "new2")
        #expect(open.role == .controller)
    }
}
