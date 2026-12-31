// RemoteTerminalBridgeObserverReplayTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// An observer's replay waits for its surface to have the controller's grid.
nonisolated struct RemoteTerminalBridgeObserverReplayTests {
    typealias Harness = RemoteTerminalBridgeFixtures.Harness
    /// The Pane's grid, which `Harness.start()` reports as the viewport.
    static let pane = RemoteTerminalBridgeFixtures.grid
    static let controller = TerminalGrid(columns: 132, rows: 43)

    static func observer() async throws -> (Harness, FakeRemoteChannel.Open) {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        let open = try await harness.start()
        return (harness, open)
    }

    @Test func observerReplayWaitsForTheGrid() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        open.events(.frame(.geometry(Self.controller)))
        #expect(harness.sink.calls.isEmpty)
    }

    @Test func observerReplayIsDeliveredWhenTheSurfaceReportsTheGrid() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.geometry(Self.controller)))
        harness.bridge.handleResize(Self.controller)
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])
    }

    @Test func geometryReleasesTheReplayWhenTheSurfaceAlreadyHasTheGrid() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.geometry(Self.pane)))
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])
    }

    /// A `stream.geometryFirst` server: `geometry` before the replay.
    @Test func observerReplayIsDeliveredAtOnceWhenTheGridAlreadyMatches() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.geometry(Self.controller)))
        #expect(harness.bridge.snapshot.grid == Self.controller)
        harness.bridge.handleResize(Self.controller)
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])
        // The repeat after `replayEnd` changes nothing.
        open.events(.frame(.geometry(Self.controller)))
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])
    }

    @Test func leadingGeometryIsReportedWhileConnectingAsAnObserver() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.geometry(Self.controller)))
        let snapshot = try #require(await harness.states.next { $0.grid == Self.controller })
        #expect(snapshot.connection == .connecting)
        #expect(snapshot.role == .observer)
    }

    @Test func outputDuringTheWaitFollowsTheReplayInOrder() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        // Just under the limit, so only the grid releases it.
        let large = Data(count: RemoteTerminalBridge.heldOutputLimit - 2)
        open.events(.frame(.output(Data("1".utf8))))
        open.events(.frame(.output(large)))
        open.events(.frame(.geometry(Self.controller)))
        #expect(harness.sink.calls.isEmpty)
        harness.bridge.handleResize(Self.controller)
        open.events(.frame(.output(Data("2".utf8))))
        #expect(harness.sink.calls == [
            .discard, .replay(Data("ab".utf8)), .receive(Data("1".utf8)),
            .receive(large), .receive(Data("2".utf8)),
        ])
    }

    @Test func heldReplayReleasesWhenQueuedOutputHitsTheCap() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.geometry(Self.controller)))
        let first = Data(count: RemoteTerminalBridge.heldOutputLimit - 1)
        open.events(.frame(.output(first)))
        #expect(harness.sink.calls.isEmpty)
        open.events(.frame(.output(Data("x".utf8))))
        // Drawn at the surface's own grid, then the parser is waited for.
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8)), .receive(first), .receive(Data("x".utf8)), .wait])
        open.events(.frame(.output(Data("y".utf8))))
        #expect(harness.sink.calls.last == .receive(Data("y".utf8)))
        #expect(harness.bridge.pendingHeldRelease == nil)
    }

    @Test func heldReplayReleasesOnTheFallbackClock() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.geometry(Self.controller)))
        open.events(.frame(.output(Data("1".utf8))))
        let fallback = try #require(harness.bridge.pendingHeldRelease)
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: RemoteTerminalBridge.heldReplayFallback - .milliseconds(1)) == 0)
        #expect(harness.sink.calls.isEmpty)
        #expect(await harness.clock.advance(by: .milliseconds(1)) == 1)
        await fallback.value
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8)), .receive(Data("1".utf8))])
    }

    /// An observer keeps its Tab on the final screen, so the end of the
    /// terminal doesn't cancel the hold.
    @Test func aHeldReplayIsDrawnAfterTheTerminalEnds() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.exited(code: 1, runtimeMilliseconds: 9)))
        open.events(.ended(.finished, terminal: nil))
        #expect(harness.sink.calls.isEmpty)
        let fallback = try #require(harness.bridge.pendingHeldRelease)
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: RemoteTerminalBridge.heldReplayFallback) == 1)
        await fallback.value
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])
        #expect(harness.bridge.snapshot.connection == .ended(exitCode: 1))
    }

    @Test func releasedHoldCancelsTheFallback() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        let fallback = try #require(harness.bridge.pendingHeldRelease)
        open.events(.frame(.geometry(Self.pane)))
        await fallback.value
        #expect(harness.bridge.pendingHeldRelease == nil)
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])
    }

    /// Held bytes weren't drawn, so a hold dropped by a reconnect asks again
    /// from the last delivered byte, and a truncated reply reports them missed.
    @Test func droppedHoldKeepsTheDeliveredOffset() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let first = try await harness.start()
        first.events(.frame(.geometry(Self.pane)))
        first.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 4, truncated: false, droppedBytes: 0))))
        first.events(.frame(.replay(Data("abcd".utf8))))
        first.events(.frame(.replayEnd))
        first.events(.frame(.output(Data("ef".utf8))))
        first.events(.ended(RemoteTerminalBridgeTests.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == 6)
        second.events(.frame(.geometry(Self.controller)))
        second.events(.frame(.replayPosition(ReplayPosition(start: 6, end: 9, truncated: false, droppedBytes: 0))))
        second.events(.frame(.replay(Data("ghi".utf8))))
        second.events(.frame(.replayEnd))
        second.events(.frame(.output(Data("jk".utf8))))
        harness.sink.reset()
        second.events(.ended(RemoteTerminalBridgeTests.restarting, terminal: nil))
        let third = try await harness.nextOpen()
        #expect(third.since == 6)
        #expect(harness.sink.calls.isEmpty)
        third.events(.frame(.geometry(Self.pane)))
        third.events(.frame(.replayPosition(ReplayPosition(start: 20, end: 30, truncated: true, droppedBytes: 14))))
        third.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.missedOutput == RemoteMissedOutput(sequence: 1, droppedBytes: 14))
    }

    @Test func releasedHoldAdvancesTheOffsetPastTheHeldBytes() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let first = try await harness.start()
        first.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 4, truncated: false, droppedBytes: 0))))
        first.events(.frame(.replay(Data("abcd".utf8))))
        first.events(.frame(.replayEnd))
        first.events(.frame(.output(Data("ef".utf8))))
        first.events(.frame(.geometry(Self.pane)))
        first.events(.frame(.output(Data("g".utf8))))
        first.events(.ended(RemoteTerminalBridgeTests.restarting, terminal: nil))
        #expect(try await harness.nextOpen().since == 7)
    }

    /// A stream with no position leaves no offset, held or not, so the next
    /// attach asks from the start rather than from an earlier stream's offset.
    @Test func releasedHoldOnAPositionlessStreamForgetsTheOffset() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let first = try await harness.start()
        first.events(.frame(.geometry(Self.pane)))
        first.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 4, truncated: false, droppedBytes: 0))))
        first.events(.frame(.replay(Data("abcd".utf8))))
        first.events(.frame(.replayEnd))
        first.events(.ended(RemoteTerminalBridgeTests.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == 4)
        second.events(.frame(.geometry(Self.controller)))
        second.events(.frame(.replay(Data("ghi".utf8))))
        second.events(.frame(.replayEnd))
        harness.sink.reset()
        second.events(.frame(.geometry(Self.pane)))
        #expect(harness.sink.calls == [.discard, .replay(RemoteTerminalBridge.reset + Data("ghi".utf8))])
        second.events(.frame(.output(Data("jk".utf8))))
        second.events(.ended(RemoteTerminalBridgeTests.restarting, terminal: nil))
        #expect(try await harness.nextOpen().since == 0)
    }

    /// An observer whose replay (`abcd`, then `ef` held behind it) is held
    /// for the controller's grid, with the offset 6 once released.
    static func heldObserver() async throws -> (Harness, FakeRemoteChannel.Open) {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let first = try await harness.start()
        first.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 4, truncated: false, droppedBytes: 0))))
        first.events(.frame(.replay(Data("abcd".utf8))))
        first.events(.frame(.replayEnd))
        first.events(.frame(.output(Data("ef".utf8))))
        return (harness, first)
    }

    /// Output queued behind a release that a reconnect drops before the
    /// release takes it was never drawn, so it isn't counted.
    @Test func releasedOutputDroppedByAReconnectStaysMissed() async throws {
        let (harness, first) = try await Self.heldObserver()
        let bridge = harness.bridge
        harness.sink.onReplay = { [sink = harness.sink] _ in
            sink.onReplay = nil
            first.events(.frame(.output(Data("xyz".utf8))))
            bridge.attachNowForTesting(role: .observer)
        }
        harness.bridge.observerLayoutSettled()
        let second = try await harness.nextOpen()
        #expect(second.since == 6)
        #expect(!harness.sink.calls.contains(.receive(Data("xyz".utf8))))
        second.events(.frame(.replayPosition(ReplayPosition(start: 20, end: 30, truncated: true, droppedBytes: 14))))
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.missedOutput == RemoteMissedOutput(sequence: 1, droppedBytes: 14))
    }

    /// The two waits of a live stream: past the limit of what may wait behind
    /// a held replay, and after a chunk of ordinary output.
    @Test func waitingForTheParserHoldsUpNoLayout() async throws {
        let (harness, open) = try await Self.heldObserver()
        let layouts = harness.sink.layOutDuringWaits(harness.bridge)
        let much = Data(repeating: 0x78, count: RemoteTerminalBridge.backpressureChunk)
        let isOver = AsyncMailbox<Void>()
        DispatchQueue.global().async {
            open.events(.frame(.output(much)))
            open.events(.frame(.output(much)))
            isOver.put(())
        }
        #expect(await isOver.next() != nil)
        #expect(layouts.buffered == [true, true])
        #expect(harness.sink.calls == [.discard, .replay(Data("abcd".utf8)), .receive(Data("ef".utf8)), .receive(much), .wait, .receive(much), .wait])
    }

    @Test func outputQueuedBehindAReleaseCountsOnceFed() async throws {
        let (harness, first) = try await Self.heldObserver()
        harness.sink.onReplay = { [sink = harness.sink] _ in
            sink.onReplay = nil
            first.events(.frame(.output(Data("xyz".utf8))))
        }
        harness.bridge.observerLayoutSettled()
        #expect(harness.sink.calls.contains(.receive(Data("xyz".utf8))))
        first.events(.ended(RemoteTerminalBridgeTests.restarting, terminal: nil))
        #expect(try await harness.nextOpen().since == 9)
    }

    @Test func closeCancelsTheHeldFallback() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        let fallback = try #require(harness.bridge.pendingHeldRelease)
        harness.bridge.close()
        try #require(fallback.isCancelled)
        #expect(harness.bridge.pendingHeldRelease == nil)
        await fallback.value
        #expect(harness.sink.calls.isEmpty)
    }

    @Test func detachCancelsTheHeldFallback() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        let fallback = try #require(harness.bridge.pendingHeldRelease)
        harness.bridge.detach()
        try #require(fallback.isCancelled)
        #expect(harness.bridge.pendingHeldRelease == nil)
        await fallback.value
        #expect(harness.sink.calls.isEmpty)
    }

    @Test func observerLayoutSettledReleasesTheReplay() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.geometry(Self.controller)))
        harness.bridge.observerLayoutSettled()
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])
        harness.bridge.observerLayoutSettled()
        #expect(harness.sink.calls.count == 2)
    }

    @Test func becomingControllerReleasesTheHeldReplay() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.role(.controller)))
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])
    }

    @Test func staleStreamDropsTheHeldReplay() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replay(Data("old".utf8))))
        open.events(.frame(.replayEnd))
        harness.bridge.reattach(role: .observer)
        let next = try await harness.nextOpen()
        harness.bridge.observerLayoutSettled()
        open.events(.frame(.geometry(Self.pane)))
        #expect(harness.sink.calls.isEmpty)
        next.events(.frame(.geometry(Self.pane)))
        next.events(.frame(.replay(Data("new".utf8))))
        next.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(RemoteTerminalBridge.reset + Data("new".utf8))])
    }

    @Test func controllerReplayIsNeverHeld() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])
    }

    @Test func observerResizeStillSendsNothing() async throws {
        let (harness, open) = try await Self.observer()
        open.events(.frame(.replayEnd))
        open.events(.frame(.geometry(Self.controller)))
        harness.bridge.handleResize(Self.controller)
        harness.bridge.handleWrite(Data("x".utf8))
        #expect(open.handle.sent.buffered.isEmpty)
    }

    /// Belfry 0087's `refusal` frame comes before the refusal's `error`; it
    /// changes nothing on its own, and the `ended` that follows reads its reason.
    @Test func refusalFrameIsIgnored() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.refusal(StreamRefusal(reason: StreamRefusalReason.sincePastEnd, message: "since 9 is past the terminal's output (3)"))))
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.bridge.snapshot.connection == .connecting)
    }

    @Test func heldObserverReplayJoinsWithoutAReset() async throws {
        let (harness, first) = try await Self.observer()
        first.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 2, truncated: false, droppedBytes: 0))))
        first.events(.frame(.replay(Data("ab".utf8))))
        first.events(.frame(.replayEnd))
        first.events(.frame(.geometry(Self.pane)))
        first.events(.frame(.output(Data("cd".utf8))))
        harness.bridge.reattach(role: .observer)
        let second = try await harness.nextOpen()
        #expect(second.since == 4)
        harness.sink.reset()
        second.events(.frame(.geometry(Self.controller)))
        second.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 6, truncated: false, droppedBytes: 0))))
        second.events(.frame(.replay(Data("abcd\u{07}!".utf8))))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls.isEmpty)
        harness.bridge.handleResize(Self.controller)
        #expect(harness.sink.calls == [.unseenReplay(Data("\u{07}!".utf8), from: 0)])
    }

    /// What scrolls the old screen away is right for any grid, also one the
    /// surface gets after the reply came.
    @Test func heldObserverGapScrollsTheOldScreenAway() async throws {
        let (harness, first) = try await Self.observer()
        first.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 2, truncated: false, droppedBytes: 0))))
        first.events(.frame(.replay(Data("ab".utf8))))
        first.events(.frame(.replayEnd))
        first.events(.frame(.geometry(Self.pane)))
        harness.bridge.reattach(role: .observer)
        let second = try await harness.nextOpen()
        harness.sink.reset()
        second.events(.frame(.geometry(Self.controller)))
        second.events(.frame(.replayPosition(ReplayPosition(start: 6, end: 8, truncated: true, droppedBytes: 4))))
        second.events(.frame(.replay(Data("gh".utf8))))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls.isEmpty)
        harness.bridge.handleResize(Self.controller)
        let gap = RemoteTerminalBridge.gapPrefix
        #expect(harness.sink.calls == [.unseenReplay(gap + Data("gh".utf8), from: gap.count)])
    }

    /// Take Control reopens the stream: the screen stays as it is.
    @Test func takeControlKeepsTheScreen() async throws {
        let (harness, first) = try await Self.heldObserver()
        first.events(.frame(.geometry(Self.pane)))
        harness.sink.reset()
        harness.bridge.takeControl()
        let second = try await harness.nextOpen()
        #expect(second.role == .controller)
        #expect(second.since == 6)
        second.events(.frame(.replayPosition(ReplayPosition(start: 6, end: 6, truncated: false, droppedBytes: 0))))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    @Test func aHeldReplayRunsNoOldCopyButQueuedOutputDoes() async throws {
        let (harness, open) = try await Self.observer()
        let copy = RemoteTerminalBridgeTests.copy
        open.events(.frame(.replay(Data("a".utf8) + copy + Data("b".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.output(copy)))
        #expect(harness.sink.calls.isEmpty)
        open.events(.frame(.geometry(Self.pane)))
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8)), .receive(copy)])
    }
}
