// ProgramShowEndingTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// What can end while the server is asked about a terminal, while the question is open, and while
/// an allowed terminal is opened (#1234).
@MainActor
struct ProgramShowEndingTests {
    typealias Fixture = ProgramShowFixture
    private typealias Frames = RemoteTerminalBridgeProgramRequestTests.Frames
    private let f = Fixture()

    private func mainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    /// A lookup that hangs until its gate gets the terminal.
    private func sendGated() throws -> AsyncMailbox<Result<GatewayReply, GatewayCallError>> {
        let gate = f.calls.gate("terminals")
        try f.send()
        #expect(f.offers.isBusy)
        #expect(f.offers.offer == nil)
        return gate
    }

    private func open(_ gate: AsyncMailbox<Result<GatewayReply, GatewayCallError>>) async {
        gate.put(.success(.terminals([Fixture.terminal()])))
        await f.lookedUp()
    }

    private func expectOver(_ statuses: [ChannelStatus], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(f.statuses == statuses, sourceLocation: sourceLocation)
        #expect(f.offers.offer == nil, sourceLocation: sourceLocation)
        #expect(!f.offers.isBusy, sourceLocation: sourceLocation)
        #expect(f.store.bellFeed.entries.allSatisfy { $0.seen }, sourceLocation: sourceLocation)
        #expect(f.openedAnywhere <= 0, sourceLocation: sourceLocation)
    }

    // MARK: - During the lookup

    @Test func aSecondRequestDuringTheLookupIsBusy() async throws {
        let gate = try sendGated()
        try f.send(["ids": .array([.string("another")])])
        #expect(f.statuses == [.busy])
        await open(gate)
        #expect(f.question?.kind == .show(terminalIDs: ["theirs"]))
        try f.send(["ids": .array([.string("another")])])
        #expect(f.statuses == [.busy, .busy])
    }

    @Test func closingTheTabDuringTheLookupAsksNothing() async throws {
        let gate = try sendGated()
        f.store.closeTab(id: f.tab.id)
        #expect(!f.offers.isBusy)
        #expect(f.clock.pendingCount == 0)
        await open(gate)
        expectOver([])
        #expect(f.store.bellFeed.entries.isEmpty)
    }

    @Test(arguments: [RemoteConnectionState.reconnecting(attempt: 1), .live(.observer)])
    func losingTheConnectionOrControlDuringTheLookupAsksNothing(_ connection: RemoteConnectionState) async throws {
        let gate = try sendGated()
        f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: connection))
        await open(gate)
        expectOver([])
        #expect(f.store.bellFeed.entries.isEmpty)
    }

    @Test func turningRequestsOffDuringTheLookupAnswersOff() async throws {
        let gate = try sendGated()
        f.store.programPolicyChanged(pin: Fixture.server.pin, policy: .never)
        #expect(f.statuses == [.off])
        await open(gate)
        expectOver([.off])
    }

    @Test func quittingDuringTheLookupAsksNothing() async throws {
        let gate = try sendGated()
        f.store.isQuitting = { true }
        await open(gate)
        expectOver([])
        #expect(f.store.bellFeed.entries.isEmpty)
    }

    @Test func aTabThatMovedDuringTheLookupIsAskedWhereItIs() async throws {
        let gate = try sendGated()
        f.moveTabToFront()
        await open(gate)
        #expect(f.question?.sessionID == f.front.id)
        #expect(f.store.bellFeed.entries.first?.sessionID == f.front.id)
    }

    /// The Session goes, and the Tab with it.
    @Test func closingTheSessionDuringTheLookupAsksNothing() async throws {
        let gate = try sendGated()
        f.store.windows[0].removeSession(id: f.session.id)
        #expect(!f.offers.isBusy)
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
        f.tab.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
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
        #expect(f.offers.isBusy)
    }

    private func answer(_ id: String, on open: FakeRemoteChannel.Open) throws -> ChannelAnswer? {
        try RemoteTerminalBridgeLinkRequestTests.replies(open.handle)
            .first { $0.id == id && $0.answer == .done }?.body
            .map { try ChannelAnswer.decode(Data($0.utf8)) }
    }

    @Test func fromFrameToFrame() async throws {
        let stream = try await live()
        try await ask("a", on: stream)
        await f.lookedUp()
        #expect(try answer("a", on: stream) == nil)
        try await f.allow()
        let answer = try #require(try answer("a", on: stream))
        #expect(answer.status == .ok)
        #expect(answer.result(as: ChannelTerminalsShown.self)?.terminals.first?.tabID == f.opened.first?.id)
    }

    @Test(arguments: [ClientRequestCancelReason.callerGone, .controlMoved])
    func aCancelDuringTheLookupAsksNothingAndCostsNothing(_ reason: ClientRequestCancelReason) async throws {
        let stream = try await live()
        let gate = f.calls.gate("terminals")
        try await ask("a", on: stream)
        stream.events(.frame(Frames.cancelled("a", reason)))
        await mainTurn()
        #expect(!f.offers.isBusy)
        #expect(f.offers.pauseSeconds == nil)
        await open(gate)
        #expect(f.question == nil)
        #expect(try answer("a", on: stream) == nil)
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
        #expect(!f.offers.isBusy)
        let secondGate = f.calls.gate("terminals")
        try await ask("b", on: second, terminal: "other")
        let latest = try #require(f.offers.latestLookup)
        #expect(await f.calls.received.next { $0.kind == "terminals" } != nil)
        let list: Result<GatewayReply, GatewayCallError> = .success(.terminals([Fixture.terminal(), Fixture.terminal("other")]))
        firstGate.put(list)
        await first.work?.value
        #expect(f.question == nil)
        #expect(f.offers.isBusy)
        secondGate.put(list)
        await latest.work?.value
        #expect(f.question?.kind == .show(terminalIDs: ["other"]))
        #expect(try answer("a", on: second) == nil)
    }

    // MARK: - While the question is open

    @Test func closingTheTabWhileAskedMarksTheRowSeen() async throws {
        try await f.ask()
        #expect(f.store.bellFeed.unseenCount == 1)
        f.store.closeTab(id: f.tab.id)
        expectOver([])
        #expect(f.store.bellFeed.unseenCount == 0)
        #expect(f.clock.pendingCount == 0)
    }

    @Test func turningRequestsOffWhileAskedAnswersOff() async throws {
        try await f.ask()
        f.store.programPolicyChanged(pin: Fixture.server.pin, policy: .never)
        expectOver([.off])
    }

    // MARK: - The time until an answer

    /// The answer the bridge sends by itself, of a request that is on its way.
    private func timerAnswer(on open: FakeRemoteChannel.Open) async throws -> ChannelAnswer {
        let reply = await open.handle.sent.next { if case .clientReply(let reply) = $0 { reply.answer == .done } else { false } }
        guard case .clientReply(let reply)? = reply else { throw CancellationError() }
        return try ChannelAnswer.decode(Data(try #require(reply.body).utf8))
    }

    /// A main actor that gets to the request only when the test says so.
    private func lateLive() async throws -> (stream: FakeRemoteChannel.Open, held: AsyncMailbox<RemoteProgramRequestEvent>) {
        let stream = try await live()
        let held = AsyncMailbox<RemoteProgramRequestEvent>()
        f.tab.remote?.onProgramRequest = { held.put($0) }
        let body = try ChannelRequest(verb: ChannelVerb.terminalShow.rawValue, args: ["ids": .array([.string("theirs")])]).encoded()
        stream.events(.frame(Frames.request("a", String(decoding: body, as: UTF8.self))))
        stream.events(.frame(Frames.proceed("a")))
        #expect(await f.clock.waitForSleepers(1))
        return (stream, held)
    }

    /// The time the lookup took counts too, and Allow still works afterwards.
    @Test func afterAHundredSecondsItIsWaitingAndAllowStillOpens() async throws {
        let stream = try await live()
        let gate = f.calls.gate("terminals")
        try await ask("a", on: stream)
        #expect(await f.clock.waitForSleepers(2))
        await f.clock.advance(by: .seconds(6))
        await open(gate)
        #expect(f.question != nil)
        #expect(await f.clock.advance(by: .seconds(93)) == 0)
        try #require(await f.clock.advance(by: .seconds(1)) == 1)
        #expect(try await timerAnswer(on: stream).status == .waiting)
        stream.events(.frame(Frames.cancelled("a", .timedOut)))
        await mainTurn()
        f.offers.allow(try #require(f.offers.offer).id)
        await open(gate)
        #expect(f.opened.count == 1)
        #expect(try answer("a", on: stream) == nil)
        #expect(!f.offers.isBusy)
    }

    @Test func aLookupThatEndsAfterWaitingStillAsks() async throws {
        let (stream, held) = try await lateLive()
        let gate = f.calls.gate("terminals")
        await f.clock.advance(by: .seconds(95))
        f.store.programRequestChanged(try #require(await held.next()), on: f.tab)
        #expect(await f.clock.waitForSleepers(2))
        try #require(await f.clock.advance(by: .seconds(5)) == 1)
        #expect(try await timerAnswer(on: stream).status == .waiting)
        #expect(f.question == nil && f.offers.isBusy)
        await open(gate)
        #expect(f.question?.kind == .show(terminalIDs: ["theirs"]))
        f.offers.allow(try #require(f.offers.offer).id)
        await open(gate)
        #expect(f.opened.count == 1)
        #expect(try answer("a", on: stream) == nil)
    }

    @Test func aTimeoutDuringTheLookupStillAsks() async throws {
        let stream = try await live()
        let gate = f.calls.gate("terminals")
        try await ask("a", on: stream)
        stream.events(.frame(Frames.cancelled("a", .timedOut)))
        await mainTurn()
        #expect(f.offers.isBusy && f.offers.pauseSeconds == nil)
        await open(gate)
        #expect(f.question?.kind == .show(terminalIDs: ["theirs"]))
        #expect(try answer("a", on: stream) == nil)
    }

    @Test func aRequestTheMainActorNeverGotToAsksAndOpensNothing() async throws {
        let (stream, held) = try await lateLive()
        let lookups = f.lookups
        try #require(await f.clock.advance(by: .seconds(100)) == 1)
        #expect(try await timerAnswer(on: stream).status == .failed)
        f.store.programRequestChanged(try #require(await held.next()), on: f.tab)
        #expect(f.lookups == lookups)
        expectOver([])
        #expect(f.store.bellFeed.entries.isEmpty)
        #expect(try answer("a", on: stream) == nil)
    }

    // MARK: - After Allow

    private func allowGated() async throws -> AsyncMailbox<Result<GatewayReply, GatewayCallError>> {
        try await f.ask()
        let gate = f.calls.gate("terminals")
        f.offers.allow(try #require(f.offers.offer).id)
        #expect(f.offers.isBusy)
        return gate
    }

    @Test func aSecondRequestWhileItOpensIsBusy() async throws {
        let gate = try await allowGated()
        try f.send(["ids": .array([.string("another")])])
        #expect(f.statuses == [.busy])
        await open(gate)
        #expect(f.statuses == [.busy, .ok])
    }

    @Test func closingTheTabAfterAllowOpensNothing() async throws {
        let gate = try await allowGated()
        f.store.closeTab(id: f.tab.id)
        await open(gate)
        expectOver([])
    }

    @Test func turningRequestsOffAfterAllowOpensNothing() async throws {
        let gate = try await allowGated()
        RemoteHostRequestPolicyStore.setProgramPolicy(.never, pin: Fixture.server.pin, defaults: f.testDefaults.defaults)
        f.store.programPolicyChanged(pin: Fixture.server.pin, policy: .never)
        await open(gate)
        expectOver([.off])
    }

    @Test func quittingAfterAllowOpensNothing() async throws {
        let gate = try await allowGated()
        f.store.isQuitting = { true }
        await open(gate)
        expectOver([.failed])
    }

    @Test func turningRemoteTerminalsOffAfterAllowOpensNothing() async throws {
        let gate = try await allowGated()
        f.testDefaults.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        await open(gate)
        expectOver([.failed])
    }

    /// By then it is the user's own click. The program can't be told.
    @Test(arguments: [RemoteConnectionState.reconnecting(attempt: 1), .live(.observer)])
    func losingTheConnectionOrControlAfterAllowStillOpens(_ connection: RemoteConnectionState) async throws {
        let gate = try await allowGated()
        f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: connection))
        await open(gate)
        #expect(f.opened.count == 1)
        #expect(f.answers.isEmpty)
        #expect(!f.offers.isBusy)
    }
}
