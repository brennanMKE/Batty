// ProgramShowEndingTests.swift

@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// What can end while the server is asked about a terminal, before anything opens (#1234).
@MainActor
struct ProgramShowEndingTests {
    typealias Fixture = ProgramShowFixture
    private typealias Frames = RemoteTerminalBridgeProgramRequestFixtures.Frames
    private let f = Fixture()

    private func mainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    /// A lookup that hangs until its gate gets the terminal.
    private func sendGated() throws -> AsyncMailbox<Result<GatewayReply, GatewayCallError>> {
        let gate = f.calls.gate("terminals")
        try f.send()
        #expect(f.answers.isEmpty)
        return gate
    }

    /// Both lookups get the terminal.
    private func open(_ gate: AsyncMailbox<Result<GatewayReply, GatewayCallError>>) async {
        for _ in 0..<2 { gate.put(.success(.terminals([Fixture.terminal()]))) }
        await f.lookedUp()
    }

    private func expectOver(_ statuses: [ChannelStatus], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(f.statuses == statuses, sourceLocation: sourceLocation)
        #expect(f.store.bellFeed.entries.isEmpty, sourceLocation: sourceLocation)
        #expect(f.openedAnywhere <= 0, sourceLocation: sourceLocation)
    }

    // MARK: - During the lookup

    /// Four at a time, each with its own answer.
    @Test func moreThanFourAtOnceAreBusy() async throws {
        let gate = try sendGated()
        for _ in 1..<RemoteRequestOffers.splitLimit { try f.send(["ids": .array([.string("asking"), .string("another")])]) }
        #expect(f.answers.isEmpty)
        try f.send(["ids": .array([.string("another")])])
        #expect(f.statuses == [.busy])
        f.offers.withdraw()
        // For the four that hang, and for both lookups of the next request.
        for _ in 0..<RemoteRequestOffers.splitLimit + 2 { gate.put(.success(.terminals([Fixture.terminal("another")]))) }
        await f.lookedUp()
        expectOver([.busy])
        try await f.ask(["ids": .array([.string("another")])])
        #expect(f.statuses == [.busy, .ok])
    }

    @Test func closingTheTabDuringTheLookupOpensNothing() async throws {
        let gate = try sendGated()
        f.store.closeTab(id: f.tab.id)
        #expect(f.clock.pendingCount == 0)
        await open(gate)
        expectOver([])
    }

    /// Between the two lookups, when it was found and would open next.
    @Test(arguments: 0..<5)
    func whatEndsItBeforeTheSecondAnswerOpensNothing(how: Int) async throws {
        let gate = f.calls.gate("terminals")
        let request = try f.send()
        let first = f.offers.latestLookup
        gate.put(.success(.terminals([Fixture.terminal()])))
        await first?.work?.value
        #expect(f.offers.latestLookup !== first)
        switch how {
        case 0: f.store.cancelProgramRequest(id: request, from: f.tab.id)
        case 1: f.store.programPolicyChanged(pin: Fixture.server.pin, policy: .never)
        case 2: f.store.isQuitting = { true }
        case 3: f.testDefaults.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        default: f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: .live(.observer)))
        }
        gate.put(.success(.terminals([Fixture.terminal()])))
        await f.lookedUp()
        expectOver(how == 1 ? [.off] : how == 3 ? [.failed] : [])
    }

    @Test(arguments: [RemoteConnectionState.reconnecting(attempt: 1), .live(.observer)])
    func losingTheConnectionOrControlDuringTheLookupOpensNothing(_ connection: RemoteConnectionState) async throws {
        let gate = try sendGated()
        f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: connection))
        await open(gate)
        expectOver([])
    }

    @Test func turningRequestsOffDuringTheLookupAnswersOff() async throws {
        let gate = try sendGated()
        f.store.programPolicyChanged(pin: Fixture.server.pin, policy: .never)
        #expect(f.statuses == [.off])
        await open(gate)
        expectOver([.off])
    }

    @Test func quittingDuringTheLookupOpensNothing() async throws {
        let gate = try sendGated()
        f.store.isQuitting = { true }
        await open(gate)
        expectOver([])
    }

    /// The Session goes, and the Tab with it.
    @Test func closingTheSessionDuringTheLookupOpensNothing() async throws {
        let gate = try sendGated()
        f.store.windows[0].removeSession(id: f.session.id)
        await open(gate)
        expectOver([])
    }

    // MARK: - On a stream

    /// Requests that come as frames, through the bridge.
    private func live() async throws -> FakeRemoteChannel.Open {
        f.tab.remote?.onProgramRequest = { [weak store = f.store, weak tab = f.tab] event in
            guard let store, let tab else { return }
            store.programRequestChanged(event, on: tab)
        }
        f.tab.remoteBridge?.handleResize(RemoteTerminalBridgeFixtures.grid)
        return try await opened()
    }

    private func opened() async throws -> FakeRemoteChannel.Open {
        let open = try #require(await f.channel.opens.next())
        await f.tab.remoteBridge?.pendingAttach?.value
        open.events(.frame(.replayEnd))
        await mainTurn()
        #expect(f.tab.remote?.connection == .live(.controller))
        return open
    }

    private func ask(_ id: String, on open: FakeRemoteChannel.Open, terminal: String = "theirs") async throws {
        let body = try ChannelRequest(verb: ChannelVerb.terminalShow.rawValue, args: ["ids": .array([.string(terminal)])]).encoded()
        open.events(.frame(Frames.request(id, String(decoding: body, as: UTF8.self))))
        open.events(.frame(Frames.proceed(id)))
        await mainTurn()
    }

    private func answer(_ id: String, on open: FakeRemoteChannel.Open) throws -> ChannelAnswer? {
        try RemoteTerminalBridgeLinkRequestFixtures.replies(open.handle)
            .first { $0.id == id && $0.answer == .done }?.body
            .map { try ChannelAnswer.decode(Data($0.utf8)) }
    }

    @Test func fromFrameToFrame() async throws {
        let stream = try await live()
        let gate = f.calls.gate("terminals")
        try await ask("a", on: stream)
        #expect(try answer("a", on: stream) == nil)
        await open(gate)
        let answer = try #require(try answer("a", on: stream))
        #expect(answer.status == .ok)
        #expect(answer.result(as: ChannelTerminalsShown.self)?.terminals.first?.tabID == f.opened.first?.id)
    }

    /// Whoever ends it: the program, control that moved, or Belfry's own time limit.
    @Test(arguments: [ClientRequestCancelReason.callerGone, .controlMoved, .timedOut])
    func aCancelDuringTheLookupOpensNothing(_ reason: ClientRequestCancelReason) async throws {
        let stream = try await live()
        let gate = f.calls.gate("terminals")
        try await ask("a", on: stream)
        stream.events(.frame(Frames.cancelled("a", reason)))
        await mainTurn()
        await open(gate)
        expectOver([])
        #expect(try answer("a", on: stream) == nil)
    }

    /// Two requests with one envelope id: ending the second leaves the first one alone.
    @Test func aRepeatedEnvelopeIDEndsOnlyItsOwnRequest() async throws {
        let stream = try await live()
        let body = String(decoding: try ChannelRequest(verb: ChannelVerb.terminalShow.rawValue, args: ["ids": Fixture.ids("theirs")]).encoded(), as: UTF8.self)
        // A gate has room for one that waits, so each request gets its own.
        var gates: [AsyncMailbox<Result<GatewayReply, GatewayCallError>>] = []
        for id in ["a", "b"] {
            gates.append(f.calls.gate("terminals"))
            stream.events(.frame(Frames.request(id, body)))
            stream.events(.frame(Frames.proceed(id)))
            #expect(await f.calls.received.next { $0.kind == "terminals" } != nil)
        }
        let second = f.offers.latestLookup
        stream.events(.frame(Frames.cancelled("b")))
        await mainTurn()
        // Ends only when the lookup is cancelled: this clock stands still.
        await second?.timer?.value
        let list: Result<GatewayReply, GatewayCallError> = .success(.terminals([Fixture.terminal()]))
        gates[1].put(list)
        await second?.work?.value
        #expect(f.opened.isEmpty)
        // The second lookup of "a" takes the newest gate.
        gates[1].put(list)
        gates[0].put(list)
        #expect(await stream.handle.sent.next { if case .clientReply(let reply) = $0 { reply.id == "a" && reply.answer == .done } else { false } } != nil)
        #expect(f.opened.count == 1)
        #expect(try answer("b", on: stream) == nil)
    }

    /// The answer about the first request comes while the second one is looked up.
    @Test func aDropAndReconnectDuringTheLookupLeavesTheOldAnswerWorthNothing() async throws {
        let stream = try await live()
        let firstGate = f.calls.gate("terminals")
        try await ask("a", on: stream)
        let first = try #require(f.offers.latestLookup)
        #expect(await f.calls.received.next { $0.kind == "terminals" } != nil)
        f.tab.remoteBridge?.reattach(role: .controller)
        let second = try await opened()
        let secondGate = f.calls.gate("terminals")
        try await ask("b", on: second, terminal: "other")
        #expect(await f.calls.received.next { $0.kind == "terminals" } != nil)
        let list: Result<GatewayReply, GatewayCallError> = .success(.terminals([Fixture.terminal(), Fixture.terminal("other")]))
        firstGate.put(list)
        await first.work?.value
        #expect(f.opened.isEmpty)
        for _ in 0..<2 { secondGate.put(list) }
        await f.lookedUp()
        #expect(f.opened.map { $0.remote?.terminalID } == ["other"])
        #expect(try answer("b", on: second)?.status == .ok)
        #expect(try answer("a", on: second) == nil)
    }

    // MARK: - The time until an answer

    @Test func aRequestTheMainActorNeverGotToOpensNothing() async throws {
        let stream = try await live()
        let held = AsyncMailbox<RemoteProgramRequestEvent>()
        f.tab.remote?.onProgramRequest = { held.put($0) }
        let body = try ChannelRequest(verb: ChannelVerb.terminalShow.rawValue, args: ["ids": .array([.string("theirs")])]).encoded()
        stream.events(.frame(Frames.request("a", String(decoding: body, as: UTF8.self))))
        stream.events(.frame(Frames.proceed("a")))
        #expect(await f.clock.waitForSleepers(1))
        let lookups = f.lookups
        try #require(await f.clock.advance(by: .seconds(100)) == 1)
        let reply = await stream.handle.sent.next { if case .clientReply(let reply) = $0 { reply.answer == .done } else { false } }
        guard case .clientReply(let reply)? = reply else { throw CancellationError() }
        #expect(try ChannelAnswer.decode(Data(try #require(reply.body).utf8)).status == .failed)
        f.store.programRequestChanged(try #require(await held.next()), on: f.tab)
        #expect(f.lookups == lookups)
        expectOver([])
        #expect(try answer("a", on: stream) == nil)
    }

    /// 100 s after `received` the bridge says so, with the names that every answer has. Belfry has its
    /// answer then, so what the lookup leads to is sent to nobody.
    @Test func aLookupThatTakesTooLongIsAnsweredWaiting() async throws {
        let stream = try await live()
        let id = try ChannelRequest(verb: ChannelVerb.id.rawValue).encoded()
        stream.events(.frame(Frames.request("n", String(decoding: id, as: UTF8.self))))
        stream.events(.frame(Frames.proceed("n")))
        await mainTurn()
        let told = try #require(try answer("n", on: stream))
        let gate = f.calls.gate("terminals")
        try await ask("a", on: stream)
        #expect(await f.clock.waitForSleepers(2))
        // The lookup's own limit is shorter, so that one is switched off.
        f.offers.latestLookup?.timer?.cancel()
        await f.clock.advance(by: RemoteProgramRequestInbox.answerLimit)
        let reply = await stream.handle.sent.next { if case .clientReply(let reply) = $0 { reply.id == "a" && reply.answer == .done } else { false } }
        guard case .clientReply(let reply)? = reply else { throw CancellationError() }
        let waiting = try ChannelAnswer.decode(Data(try #require(reply.body).utf8))
        #expect(waiting.status == .waiting)
        #expect(waiting.mac == told.mac && waiting.mac != nil && waiting.app == told.app)
        await open(gate)
        #expect(f.opened.count == 1)
        #expect(try answer("a", on: stream) == nil)
    }
}
