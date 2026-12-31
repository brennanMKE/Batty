// RemoteInputProgressTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

/// What a server says about typing from before a lost connection (#1197).
nonisolated struct RemoteInputProgressTests {
    typealias Base = RemoteTerminalBridgeTests

    private func live(tells: Bool = true) async throws -> (RemoteTerminalBridgeFixtures.Harness, FakeRemoteChannel.Open) {
        let (harness, open) = try await Base.liveController()
        if tells { harness.channel.offer([ServerCapability.streamInputProgress]) }
        return (harness, open)
    }

    private func type(_ keys: [String], into harness: RemoteTerminalBridgeFixtures.Harness) {
        for key in keys { harness.bridge.handleWrite(Data(key.utf8)) }
    }

    private func sent(on open: FakeRemoteChannel.Open) -> [(seq: UInt64, text: String)] {
        open.handle.sent.buffered.compactMap { if case .sequencedInput(let seq, let data) = $0 { (seq, String(decoding: data, as: UTF8.self)) } else { nil } }
    }

    /// Drops the stream, and the next one replays. `after` is the backoff.
    private func reconnect(_ harness: RemoteTerminalBridgeFixtures.Harness, dropping open: FakeRemoteChannel.Open, after: Duration = .seconds(1), while away: () -> Void = {}) async throws -> FakeRemoteChannel.Open {
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        away()
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: after) == 1)
        let next = try await harness.nextOpen()
        next.events(.frame(Base.nothingPrinted))
        next.events(.frame(.replayEnd))
        return next
    }

    private func accept(_ seq: UInt64?, on open: FakeRemoteChannel.Open) {
        open.events(.frame(.geometry(RemoteTerminalBridgeFixtures.grid)))
        open.events(.frame(.inputProgress(InputProgress(written: nil, accepted: seq))))
    }

    // MARK: - All of it arrived

    @Test func everythingAcceptedMentionsNothing() async throws {
        let (harness, first) = try await live()
        type(["l", "s", "\r"], into: harness)
        let second = try await reconnect(harness, dropping: first)
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.bridge.snapshot.lostInput == nil)
        accept(sent(on: first).last?.seq, on: second)
        #expect(harness.bridge.snapshot.lostInput == nil)
        #expect(harness.clock.pendingCount == 0)
        #expect(sent(on: second).isEmpty)
    }

    /// A line that arrived whole is no trap, however much of it was without an answer.
    @Test func returnIsNotHeldBackWhenAllArrived() async throws {
        let (harness, first) = try await live()
        type(["rm -rf ", "./x"], into: harness)
        let second = try await reconnect(harness, dropping: first)
        accept(sent(on: first).last?.seq, on: second)
        type(["\r"], into: harness)
        #expect(sent(on: second).map(\.text) == ["\r"])
        // Nor does what is known now count as lost at the next drop.
        second.events(.frame(.inputAck(seq: try #require(sent(on: second).last).seq)))
        let third = try await reconnect(harness, dropping: second)
        #expect(harness.bridge.snapshot.lostInput == nil)
        #expect(harness.bridge.pendingInputWait == nil)
        type(["\r"], into: harness)
        #expect(sent(on: third).map(\.text) == ["\r"])
    }

    /// The stream drops again before the server's word: the next one brings it.
    @Test func theNextStreamCanTellToo() async throws {
        let (harness, first) = try await live()
        type(["ls"], into: harness)
        let second = try await reconnect(harness, dropping: first)
        let third = try await reconnect(harness, dropping: second)
        #expect(harness.bridge.snapshot.lostInput == nil)
        accept(sent(on: first).last?.seq, on: third)
        #expect(harness.bridge.snapshot.lostInput == nil)
        type(["\r"], into: harness)
        #expect(sent(on: third).map(\.text) == ["\r"])
    }

    // MARK: - Something may be missing

    @Test(arguments: [0, 1, nil])
    func aMissingKeyIsMentioned(accepted: Int?) async throws {
        let (harness, first) = try await live()
        type(["rm", " -rf ", "./"], into: harness)
        let second = try await reconnect(harness, dropping: first)
        accept(accepted.map { sent(on: first)[$0].seq }, on: second)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        type(["x", "\r"], into: harness)
        #expect(sent(on: second).map(\.text) == ["x"], "nothing is sent twice, and the Return waits")
        #expect(harness.bridge.snapshot.lostInput?.keptReturn == true)
    }

    @Test func keysTypedWhileAwayAreMentioned() async throws {
        let (harness, first) = try await live()
        type(["l"], into: harness)
        let second = try await reconnect(harness, dropping: first) { type(["s"], into: harness) }
        // Nothing to wait for: these never went out.
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        accept(sent(on: first).last?.seq, on: second)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        #expect(sent(on: second).isEmpty)
    }

    /// The server keeps only the highest number, so a later key that arrived says nothing about an earlier stream's.
    @Test func aLaterKeyDoesNotProveAnEarlierOne() async throws {
        let (harness, first) = try await live()
        type(["ls"], into: harness)
        let second = try await reconnect(harness, dropping: first)
        type([" -l"], into: harness)
        let third = try await reconnect(harness, dropping: second)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        accept(sent(on: second).last?.seq, on: third)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
    }

    @Test func aRefusedKeyIsNotTakenForArrived() async throws {
        let (harness, first) = try await live()
        type(["a", "b"], into: harness)
        first.events(.frame(.error("input refused: the terminal has too much input waiting (limit 64 MiB); this frame's input is not written (seq \(sent(on: first)[0].seq))")))
        let second = try await reconnect(harness, dropping: first)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        accept(sent(on: first).last?.seq, on: second)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
    }

    @Test func aHigherNumberIsNotThisTabs() async throws {
        let (harness, first) = try await live()
        type(["ls"], into: harness)
        let second = try await reconnect(harness, dropping: first)
        accept(.max, on: second)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
    }

    // MARK: - Numbers

    /// The server compares numbers over all streams of this Mac: after a relaunch, and between two Tabs.
    @Test func numbersRiseFromTabToTab() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let (before, a) = try await live()
        before.clock.setWallClock(start)
        type(["a", "b", "c"], into: before)
        let (after, b) = try await live()
        after.clock.setWallClock(start.addingTimeInterval(1))
        type(["d"], into: after)
        before.clock.setWallClock(start.addingTimeInterval(2))
        type(["e"], into: before)
        let all = sent(on: a).prefix(3).map(\.seq) + sent(on: b).map(\.seq) + sent(on: a).suffix(1).map(\.seq)
        #expect(all == all.sorted() && Set(all).count == 5)
        #expect(all[0] == 1_800_000_000_000_000)
        #expect(all[2] == all[0] + 2)
    }

    @Test func aClockSetBackProvesNothing() async throws {
        let (harness, first) = try await live()
        harness.clock.setWallClock(Date(timeIntervalSince1970: 1_800_000_000))
        type(["a"], into: harness)
        harness.clock.setWallClock(Date(timeIntervalSince1970: 1_700_000_000))
        type(["b"], into: harness)
        #expect(sent(on: first).map(\.seq) == [1_800_000_000_000_000, 1_800_000_000_000_001])
        // A new Tab starts below what the server has seen.
        let (later, open) = try await live()
        later.clock.setWallClock(Date(timeIntervalSince1970: 1_700_000_000))
        type(["c"], into: later)
        let second = try await reconnect(later, dropping: open)
        accept(1_800_000_000_000_001, on: second)
        #expect(later.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
    }

    // MARK: - No word from the server

    @Test func withoutTheFrameTheNoticeComesAfterASecond() async throws {
        let (harness, first) = try await live()
        type(["ls"], into: harness)
        let second = try await reconnect(harness, dropping: first)
        #expect(harness.bridge.snapshot.lostInput == nil)
        let wait = try #require(harness.bridge.pendingInputWait)
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        await wait.value
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        // Too late.
        accept(sent(on: first).last?.seq, on: second)
        type(["\r"], into: harness)
        #expect(sent(on: second).isEmpty)
        #expect(harness.bridge.snapshot.lostInput?.keptReturn == true)
    }

    /// The server tells before anything else of the live stream.
    @Test(arguments: [StreamFrame.output(Data("x".utf8)), .role(.observer), .inputAck(seq: 1)])
    func anythingLaterEndsTheWait(frame: StreamFrame) async throws {
        let (harness, first) = try await live()
        type(["ls"], into: harness)
        let second = try await reconnect(harness, dropping: first)
        second.events(.frame(.status(TerminalStatusReport())))
        #expect(harness.bridge.snapshot.lostInput == nil)
        second.events(.frame(frame))
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        #expect(harness.bridge.pendingInputWait == nil)
    }

    /// As without the server's word: the line may have lost its beginning.
    @Test func aReturnDoesNotWaitForTheWord() async throws {
        let (harness, first) = try await live()
        type(["rm -rf "], into: harness)
        let second = try await reconnect(harness, dropping: first)
        type(["./x", "\r"], into: harness)
        #expect(sent(on: second).map(\.text) == ["./x"])
        #expect(harness.bridge.snapshot.lostInput?.keptReturn == true)
        type(["\r"], into: harness)
        #expect(sent(on: second).map(\.text) == ["./x", "\r"])
    }

    @Test func aFinishedLineHoldsNoReturnBackMeanwhile() async throws {
        let (harness, first) = try await live()
        type(["make\r"], into: harness)
        let second = try await reconnect(harness, dropping: first)
        type(["ls", "\r"], into: harness)
        #expect(sent(on: second).map(\.text) == ["ls", "\r"])
        #expect(harness.bridge.snapshot.lostInput == nil)
        accept(nil, on: second)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        type(["\r"], into: harness)
        #expect(sent(on: second).count == 3)
    }

    /// A server that doesn't offer it, and a helper that wouldn't pass it on.
    @Test(arguments: [true, false])
    func anOlderServerIsAsToday(isHelperOld: Bool) async throws {
        let (harness, first) = try await live(tells: isHelperOld)
        if isHelperOld {
            harness.channel.setStatus(.connected(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelFixtures.readyKey, readsRawOutput: true)))
        }
        type(["ls"], into: harness)
        _ = try await reconnect(harness, dropping: first)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        #expect(harness.bridge.pendingInputWait == nil)
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func aFrameNobodyWaitsForChangesNothing() async throws {
        let (harness, first) = try await live()
        accept(7, on: first)
        accept(nil, on: first)
        #expect(harness.bridge.snapshot.lostInput == nil)
        type(["ls"], into: harness)
        accept(sent(on: first).last?.seq, on: first)
        let second = try await reconnect(harness, dropping: first)
        accept(nil, on: second)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1), "only an answer after the drop counts")
    }

    @Test func aClosedTabWaitsForNothing() async throws {
        let (harness, first) = try await live()
        type(["ls"], into: harness)
        _ = try await reconnect(harness, dropping: first)
        #expect(await harness.clock.waitForSleepers(1))
        harness.bridge.close()
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.bridge.snapshot.lostInput == nil)
    }
}
