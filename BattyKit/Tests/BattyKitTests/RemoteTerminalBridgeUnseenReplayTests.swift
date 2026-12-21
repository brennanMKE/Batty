// RemoteTerminalBridgeUnseenReplayTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A reattach marks the replay bytes past the offset this Tab last drew as
/// unseen, so the alerts raised while it was away ring once.
nonisolated struct RemoteTerminalBridgeUnseenReplayTests {
    typealias Harness = RemoteTerminalBridgeTests.Harness
    static let reset = RemoteTerminalBridge.reset
    static let a = Data("first screen\n".utf8)
    static let b = Data("live line\n".utf8)
    static let c = Data("while away\u{07}\n".utf8)

    static func position(_ start: Int, _ end: Int, truncated: Bool = false) -> StreamFrame {
        .replayPosition(ReplayPosition(start: UInt64(start), end: UInt64(end), truncated: truncated, droppedBytes: truncated ? UInt64(start) : 0))
    }

    /// Attached with A replayed and B live: the Tab has drawn `|A|+|B|` bytes.
    static func drewAAndB(_ harness: Harness) async throws -> FakeRemoteChannel.Open {
        let open = try await harness.start()
        open.events(.frame(position(0, a.count)))
        open.events(.frame(.replay(a)))
        open.events(.frame(.replayEnd))
        open.events(.frame(.output(b)))
        harness.bridge.reattach(role: .controller)
        let second = try await harness.nextOpen()
        #expect(second.since == UInt64(a.count + b.count))
        harness.sink.reset()
        return second
    }

    @Test func firstAttachReplaysEverythingAsSeen() async throws {
        let harness = Harness()
        let open = try await harness.start()
        harness.sink.reset()
        open.events(.frame(Self.position(0, Self.a.count)))
        open.events(.frame(.replay(Self.a)))
        open.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Self.a)])
    }

    @Test func reattachMarksOutputPastTheSavedOffsetUnseen() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        let all = Self.a + Self.b + Self.c
        second.events(.frame(Self.position(0, all.count)))
        second.events(.frame(.replay(all)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .unseenReplay(Self.reset + all, from: Self.reset.count + Self.a.count + Self.b.count)])
    }

    @Test func reattachWithNothingNewReplaysAsSeen() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        let all = Self.a + Self.b
        second.events(.frame(Self.position(0, all.count)))
        second.events(.frame(.replay(all)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Self.reset + all)])
    }

    @Test func truncatedReplayIsAllUnseen() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        let start = Self.a.count + Self.b.count + 40
        // Starts with a sequence, so the mid-stream string rule (#0940)
        // doesn't read the bell as the end of an OSC payload and cut it.
        let kept = Data("\u{1B}[0m".utf8) + Self.c
        second.events(.frame(Self.position(start, start + kept.count, truncated: true)))
        second.events(.frame(.replay(kept)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .unseenReplay(Self.reset + kept, from: Self.reset.count)])
    }

    @Test func wrappedBufferStillHoldingTheOffsetMarksOnlyTheTail() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        // The buffer lost A's first 5 bytes but still holds the saved offset.
        let kept = (Self.a + Self.b).dropFirst(5) + Self.c
        let since = Self.a.count + Self.b.count
        second.events(.frame(Self.position(5, 5 + kept.count)))
        second.events(.frame(.replay(Data(kept))))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .unseenReplay(Self.reset + kept, from: Self.reset.count + since - 5)])
    }

    @Test func skippedStringPrefixShiftsTheUnseenStart() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        // A buffer that wrapped into an OSC payload: the rest of it is
        // skipped, and the unseen start moves down with it.
        let tail = Data("QUJD\u{07}".utf8)
        let since = Self.a.count + Self.b.count
        let start = since - 2
        let replay = tail + Self.c
        second.events(.frame(Self.position(start, start + replay.count)))
        second.events(.frame(.replay(replay)))
        second.events(.frame(.replayEnd))
        // `since - start` is 2, inside the 5 skipped bytes: clamped to the reset.
        #expect(harness.sink.calls == [.discard, .unseenReplay(Self.reset + Self.c, from: Self.reset.count)])
    }

    @Test func serverWithoutPositionsReplaysAsSeen() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        let all = Self.a + Self.b + Self.c
        second.events(.frame(.replay(all)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Self.reset + all)])
    }

    @Test func sinceResetAfterRefusalReplaysAsSeen() async throws {
        let harness = Harness()
        harness.channel.reply(RemoteTerminalBridgeTests.serving([RemoteTerminalBridgeTests.info()], capabilities: nil))
        let second = try await Self.drewAAndB(harness)
        RemoteTerminalBridgeTests.refuse(second, reason: StreamRefusalReason.sincePastEnd, text: "offset gone")
        let third = try await harness.nextOpen()
        #expect(third.since == 0)
        let all = Self.c
        third.events(.frame(Self.position(0, all.count)))
        third.events(.frame(.replay(all)))
        third.events(.frame(.replayEnd))
        #expect(harness.sink.calls.last == .replay(Self.reset + all))
    }

    struct PolicyCase: Sendable, CustomTestStringConvertible {
        var since: UInt64?
        var sentSavedOffset = true
        var positionKnown = true
        var start: UInt64? = 0
        var received: Int
        var skipped = 0
        var prefix = 2
        var expected: Int?
        var testDescription: String

        static let all: [PolicyCase] = [
            PolicyCase(since: 0, sentSavedOffset: false, received: 10, prefix: 0, expected: nil, testDescription: "first attach"),
            PolicyCase(since: 4, positionKnown: false, start: nil, received: 10, expected: nil, testDescription: "no position"),
            PolicyCase(since: nil, received: 10, expected: nil, testDescription: "since disabled"),
            PolicyCase(since: 4, received: 10, expected: 6, testDescription: "tail unseen"),
            PolicyCase(since: 10, received: 10, expected: nil, testDescription: "since at end"),
            PolicyCase(since: 12, received: 10, expected: nil, testDescription: "since past end"),
            PolicyCase(since: 3, start: 8, received: 10, expected: 2, testDescription: "wrapped past since"),
            PolicyCase(since: 8, start: 8, received: 10, expected: 2, testDescription: "since at start"),
            PolicyCase(since: 12, start: 8, received: 10, expected: 6, testDescription: "start before since"),
            PolicyCase(since: 6, received: 10, skipped: 3, expected: 5, testDescription: "skip before since"),
            PolicyCase(since: 2, received: 10, skipped: 3, expected: 2, testDescription: "skip past since"),
            PolicyCase(since: 4, received: 4, skipped: 4, expected: nil, testDescription: "all skipped"),
        ]
    }

    @Test(arguments: PolicyCase.all)
    func unseenStartPolicy(_ policy: PolicyCase) {
        #expect(RemoteTerminalBridge.unseenStart(
            since: policy.since,
            sentSavedOffset: policy.sentSavedOffset,
            positionKnown: policy.positionKnown,
            start: policy.start,
            received: policy.received,
            skipped: policy.skipped,
            prefix: policy.prefix,
        ) == policy.expected)
    }
}
