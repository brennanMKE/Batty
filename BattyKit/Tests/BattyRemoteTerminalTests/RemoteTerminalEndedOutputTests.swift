// RemoteTerminalEndedOutputTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// What a remote Tab does with the last output of a terminal that ended
/// while the Tab was disconnected, or while Batty was closed.
nonisolated struct RemoteTerminalEndedOutputTests {
    typealias Harness = RemoteTerminalBridgeFixtures.Harness
    typealias Answers = @Sendable (GatewayCall) -> Result<GatewayReply, GatewayCallError>

    static let seen = Data("building\r\n".utf8)
    static let missed = Data("error: no such file\r\n".utf8)
    static let lost = GatewayCallError.transport(domain: NSURLErrorDomain, code: -1001, message: "timed out")
    static let older = GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelFixtures.readyKey)

    /// A server that lists `t1` as ended and still has the last `kept` bytes
    /// of the `end` it printed.
    static func server(kept: Data, end: UInt64?, truncated: Bool = false) -> Answers {
        answering(raw: { .success(.rawOutput(GatewayRawOutput(bytes: kept, truncated: truncated))) }, status: { .success(status(end: end)) })
    }

    static func status(end: UInt64?) -> GatewayReply {
        let info = RemoteTerminalBridgeFixtures.info(state: .exited(code: 1))
        return .terminalStatuses([TerminalRecordStatus(id: "t1", state: .exited, record: TerminalRecord(info, outputOffset: end), terminal: info)])
    }

    static func answering(raw: @escaping @Sendable () -> Result<GatewayReply, GatewayCallError>, status: @escaping @Sendable () -> Result<GatewayReply, GatewayCallError>) -> Answers {
        { call in
            switch call {
            case .terminals: .success(.terminals([RemoteTerminalBridgeFixtures.info(state: .exited(code: 1))]))
            case .rawOutput: raw()
            case .terminalStatuses: status()
            default: .success(.done)
            }
        }
    }

    /// A controller that has drawn `seen`, and reconnects to find that the
    /// terminal ended.
    static func dropped(_ answers: @escaping Answers, drawing seen: Data = seen) async throws -> Harness {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 0, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.output(seen)))
        harness.sink.reset()
        harness.channel.reply(answers)
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(await harness.state { $0 == .ended(exitCode: 1) } != nil)
        return harness
    }

    static func reopened(_ answers: @escaping Answers, savedRole: TerminalRole = .controller) async -> Harness {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: savedRole))
        harness.channel.reply(answers)
        harness.bridge.start()
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(await harness.state { $0 == .ended(exitCode: 1) } != nil)
        return harness
    }

    /// Closes the Tab and returns whether it forgot the terminal.
    static func forgetsOnClose(_ harness: Harness) async -> Bool {
        harness.bridge.close()
        await harness.bridge.closeForget?.value
        return harness.channel.calls.buffered.contains { if case .forget = $0 { true } else { false } }
    }

    @Test func outputPrintedBeforeATerminalEndedWhileAwayIsShown() async throws {
        let harness = try await Self.dropped(Self.server(kept: Self.seen + Self.missed, end: UInt64(Self.seen.count + Self.missed.count)))
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.unseenReplay(Self.missed, from: 0)])
        #expect(harness.bridge.snapshot.endedOutput == .complete)
        #expect(harness.bridge.snapshot.connection == .ended(exitCode: 1))
    }

    @Test func nothingMissedDrawsNothing() async throws {
        let harness = try await Self.dropped(Self.server(kept: Self.seen, end: UInt64(Self.seen.count)))
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.bridge.snapshot.endedOutput == .complete)
        #expect(await Self.forgetsOnClose(harness))
    }

    @Test func moreThanTheServerKeptIsShownAsAGap() async throws {
        let harness = try await Self.dropped(Self.server(kept: Self.missed, end: 90_000, truncated: true))
        await harness.bridge.pendingEndedOutput?.value
        let prefix = RemoteTerminalBridge.gapPrefix
        #expect(harness.sink.calls == [.unseenReplay(prefix + Self.missed, from: prefix.count)])
        #expect(harness.bridge.snapshot.endedOutput == .partial)
        #expect(await Self.forgetsOnClose(harness), "the Tab shows all that the server still had")
    }

    @Test func anUnknownOffsetKeepsTheOldScreen() async throws {
        let harness = try await Self.dropped(Self.server(kept: Self.seen + Self.missed, end: nil))
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.replay(RemoteTerminalBridge.gapPrefix + Self.seen + Self.missed)])
        #expect(harness.bridge.snapshot.endedOutput == .complete, "the server dropped nothing")
    }

    /// Below the old screen when a Tab has one, else as its first screen.
    @Test func anEndedOutputThatCannotBePlacedRunsNoOldCopy() async throws {
        let kept = Self.seen + RemoteTerminalBridgeTests.copy + Self.missed
        let harness = try await Self.dropped(Self.server(kept: kept, end: nil))
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.replay(RemoteTerminalBridge.gapPrefix + Self.seen + Self.missed)])
        let reopened = await Self.reopened(Self.server(kept: kept, end: UInt64(kept.count)))
        await reopened.bridge.pendingEndedOutput?.value
        #expect(reopened.sink.calls == [.discard, .replay(Self.seen + Self.missed)])
    }

    @Test func anUnknownOffsetAfterACutMayHaveMissedOutput() async throws {
        let harness = try await Self.dropped(Self.server(kept: Self.missed, end: nil, truncated: true))
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.bridge.snapshot.endedOutput == .partial)
    }

    /// The offset can't be had, the output can: it is shown after the tries.
    @Test func outputWhoseEndIsNeverToldIsStillShown() async throws {
        let raw = GatewayReply.rawOutput(GatewayRawOutput(bytes: Self.missed, truncated: false))
        let harness = try await Self.dropped(Self.answering(raw: { .success(raw) }, status: { .failure(Self.lost) }))
        let load = harness.bridge.pendingEndedOutput
        for wait in RemoteTerminalBridge.endedOutputRetries {
            #expect(await harness.clock.waitForSleepers(1))
            #expect(harness.sink.calls.isEmpty)
            #expect(await harness.clock.advance(by: wait) == 1)
        }
        await load?.value
        #expect(harness.sink.calls == [.replay(RemoteTerminalBridge.gapPrefix + Self.missed)])
    }

    @Test func aReopenedTabShowsTheEndedOutput() async {
        let all = Self.seen + Self.missed
        let harness = await Self.reopened(Self.server(kept: all, end: UInt64(all.count)))
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.discard, .replay(all)])
        #expect(harness.bridge.snapshot.endedOutput == .complete)
        #expect(await Self.forgetsOnClose(harness))
    }

    /// The surface cut the oldest of what it was given, so nothing can be
    /// joined to it.
    @Test(arguments: [false, true])
    func aCutScreenIsReplacedByTheEndedOutput(attachedMeanwhile: Bool) async throws {
        let printed = Data(repeating: UInt8(ascii: "x"), count: RemoteTerminalBridge.detachedOutputCap + 1)
        let kept = Data("xx".utf8) + Self.missed
        let answers = Self.server(kept: kept, end: UInt64(printed.count + Self.missed.count), truncated: true)
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 0, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.output(printed)))
        harness.sink.reset()
        harness.channel.reply(answers)
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        if attachedMeanwhile { harness.bridge.surfaceAttached() }
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(await harness.state { $0 == .ended(exitCode: 1) } != nil)
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.discard, .replay(RemoteTerminalBridge.reset + kept)])
        #expect(harness.bridge.snapshot.endedOutput == .complete)
    }

    @Test func closingAfterTheOutputForgets() async throws {
        let harness = try await Self.dropped(Self.server(kept: Self.seen + Self.missed, end: UInt64(Self.seen.count + Self.missed.count)))
        await harness.bridge.pendingEndedOutput?.value
        #expect(await Self.forgetsOnClose(harness))
    }

    @Test func closingBeforeTheOutputDoesNotForget() async throws {
        let harness = try await Self.dropped(Self.answering(raw: { .failure(Self.lost) }, status: { .failure(Self.lost) }))
        let load = harness.bridge.pendingEndedOutput
        #expect(await harness.clock.waitForSleepers(1))
        #expect(harness.bridge.snapshot.endedOutput == nil)
        #expect(!(await Self.forgetsOnClose(harness)))
        await load?.value
        #expect(harness.sink.calls.isEmpty)
    }

    @Test func aFailedReadIsTriedAgainThenSaidAndNotForgotten() async throws {
        let harness = try await Self.dropped(Self.answering(raw: { .failure(Self.lost) }, status: { .success(Self.status(end: 40)) }))
        let load = harness.bridge.pendingEndedOutput
        for wait in RemoteTerminalBridge.endedOutputRetries {
            #expect(await harness.clock.waitForSleepers(1))
            #expect(harness.bridge.snapshot.endedOutput == nil)
            #expect(await harness.clock.advance(by: wait) == 1)
        }
        await load?.value
        #expect(harness.bridge.snapshot.endedOutput == .unavailable)
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.channel.calls.buffered.filter { $0.kind == "rawOutput" }.count == 3)
        #expect(!(await Self.forgetsOnClose(harness)))
    }

    @Test func aSecondTryThatWorksShowsTheOutput() async throws {
        let harness = try await Self.dropped(Self.answering(raw: { .failure(Self.lost) }, status: { .failure(Self.lost) }))
        let load = harness.bridge.pendingEndedOutput
        #expect(await harness.clock.waitForSleepers(1))
        harness.channel.reply(Self.server(kept: Self.seen + Self.missed, end: UInt64(Self.seen.count + Self.missed.count)))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        await load?.value
        #expect(harness.sink.calls == [.unseenReplay(Self.missed, from: 0)])
        #expect(await Self.forgetsOnClose(harness))
    }

    @Test(arguments: [(404, RemoteEndedOutput.gone), (409, .unavailable), (403, .unavailable)])
    func aRefusedReadIsNotTriedAgain(status: Int, expected: RemoteEndedOutput) async throws {
        let refusal = GatewayCallError.belfry(.http(status: status, message: "no"))
        let harness = try await Self.dropped(Self.answering(raw: { .failure(refusal) }, status: { .success(Self.status(end: 40)) }))
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.bridge.snapshot.endedOutput == expected)
        #expect(harness.clock.pendingCount == 0)
        #expect(!(await Self.forgetsOnClose(harness)))
    }

    /// It would close the connection of every remote Tab on a call it doesn't know.
    @Test func anOlderHelperIsNeverAsked() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.setStatus(.connected(Self.older))
        harness.channel.reply(Self.server(kept: Self.missed, end: 40))
        harness.bridge.start()
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(await harness.state { $0 == .ended(exitCode: 1) } != nil)
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.bridge.snapshot.endedOutput == .unavailable)
        #expect(harness.channel.calls.buffered.map(\.kind) == ["terminals"])
        #expect(!(await Self.forgetsOnClose(harness)))
    }

    @Test func aTabClosedMeanwhileDrawsNothing() async throws {
        let loads = AsyncMailbox<Task<Void, Never>?>()
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        let bridge = harness.bridge
        harness.channel.reply(Self.answering(raw: {
            loads.put(bridge.pendingEndedOutput)
            bridge.close()
            return .success(.rawOutput(GatewayRawOutput(bytes: Self.missed, truncated: false)))
        }, status: { .success(Self.status(end: UInt64(Self.missed.count))) }))
        bridge.start()
        bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        let load = try #require(await loads.next() ?? nil)
        await load.value
        #expect(harness.sink.calls.isEmpty)
        #expect(bridge.closeForget == nil)
    }

    @Test func anObserverNeverForgets() async {
        let harness = await Self.reopened(Self.server(kept: Self.missed, end: UInt64(Self.missed.count)), savedRole: .observer)
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.discard, .replay(Self.missed)])
        #expect(!(await Self.forgetsOnClose(harness)))
    }

    // MARK: - After a read that failed

    enum Event: CaseIterable, Sendable {
        case network, gateway

        func send(to bridge: RemoteTerminalBridge) {
            switch self {
            case .network: bridge.networkAvailable(trigger: .wake)
            case .gateway: bridge.gatewayConnected()
            }
        }
    }

    static let unreadable = answering(raw: { .failure(lost) }, status: { .failure(lost) })
    static var readable: Answers { server(kept: seen + missed, end: UInt64(seen.count + missed.count)) }

    static func reads(_ harness: Harness) -> Int {
        harness.channel.calls.buffered.filter { $0.kind == "rawOutput" }.count
    }

    /// Lets the reads in progress fail, the last one too.
    static func failTheReads(_ harness: Harness) async {
        let load = harness.bridge.pendingEndedOutput
        for wait in RemoteTerminalBridge.endedOutputRetries {
            #expect(await harness.clock.waitForSleepers(1))
            #expect(await harness.clock.advance(by: wait) == 1)
        }
        await load?.value
    }

    @Test(arguments: Event.allCases)
    func theNextEventReadsTheOutputAgain(event: Event) async throws {
        let harness = try await Self.dropped(Self.unreadable)
        await Self.failTheReads(harness)
        #expect(harness.bridge.snapshot.endedOutput == .unavailable)
        harness.channel.reply(Self.readable)
        event.send(to: harness.bridge)
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.unseenReplay(Self.missed, from: 0)])
        #expect(harness.bridge.snapshot.endedOutput == .complete)
        #expect(await Self.forgetsOnClose(harness))
    }

    @Test func eachEventReadsOnceMoreAndThenStops() async throws {
        let harness = try await Self.dropped(Self.unreadable)
        await Self.failTheReads(harness)
        #expect(Self.reads(harness) == 3)
        harness.bridge.networkAvailable(trigger: .network)
        await Self.failTheReads(harness)
        #expect(Self.reads(harness) == 6)
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.bridge.snapshot.endedOutput == .unavailable)
        #expect(!(await Self.forgetsOnClose(harness)))
    }

    /// Two events during a read give one more, once it has failed.
    @Test func eventsDuringAReadCountOnceItHasFailed() async throws {
        let harness = try await Self.dropped(Self.unreadable)
        #expect(await harness.clock.waitForSleepers(1))
        harness.bridge.networkAvailable(trigger: .wake)
        harness.bridge.gatewayConnected()
        await Self.failTheReads(harness)
        await Self.failTheReads(harness)
        #expect(Self.reads(harness) == 6)
        #expect(harness.clock.pendingCount == 0)
    }

    @Test(arguments: Event.allCases)
    func anEventAfterTheOutputIsShownReadsNothing(event: Event) async throws {
        let harness = try await Self.dropped(Self.readable)
        await harness.bridge.pendingEndedOutput?.value
        event.send(to: harness.bridge)
        await harness.bridge.pendingEndedOutput?.value
        #expect(Self.reads(harness) == 1)
        #expect(harness.sink.calls == [.unseenReplay(Self.missed, from: 0)])
    }

    /// The new helper knows the call.
    @Test func aReplacedHelperIsAsked() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.setStatus(.connected(Self.older))
        harness.channel.reply(Self.server(kept: Self.missed, end: UInt64(Self.missed.count)))
        harness.bridge.start()
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(await harness.state { $0 == .ended(exitCode: 1) } != nil)
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.bridge.snapshot.endedOutput == .unavailable)
        var newer = Self.older
        newer.readsRawOutput = true
        harness.channel.setStatus(.connected(newer))
        harness.bridge.gatewayConnected()
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.discard, .replay(Self.missed)])
        #expect(harness.bridge.snapshot.endedOutput == .complete)
    }

    /// The first replay waited for the surface's grid when the stream
    /// dropped, so the Tab had shown nothing that could have a gap after it.
    @Test func aTabThatHadDrawnNothingMissedNothing() async throws {
        let (harness, open) = try await RemoteTerminalBridgeObserverReplayTests.observer()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: UInt64(Self.seen.count), truncated: false, droppedBytes: 0))))
        open.events(.frame(.replay(Self.seen)))
        open.events(.frame(.replayEnd))
        open.events(.frame(.geometry(RemoteTerminalBridgeObserverReplayTests.controller)))
        #expect(harness.sink.calls.isEmpty)
        harness.channel.reply(Self.server(kept: Self.missed, end: 90_000, truncated: true))
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: RemoteTerminalBridgeFixtures.info(state: .exited(code: 1))))
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.discard, .replay(RemoteTerminalBridge.reset + Self.missed)])
        #expect(harness.bridge.snapshot.endedOutput == .complete)
    }
}
