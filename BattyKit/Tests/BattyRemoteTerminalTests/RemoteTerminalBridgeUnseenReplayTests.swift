// RemoteTerminalBridgeUnseenReplayTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

/// A reattach appends only the replay bytes past the offset this Tab last
/// drew, marked unseen, so the alerts raised while it was away ring once.
nonisolated struct RemoteTerminalBridgeUnseenReplayTests {
    typealias Harness = RemoteTerminalBridgeFixtures.Harness
    static let reset = RemoteTerminalBridge.reset
    static let gap = RemoteTerminalBridge.gapPrefix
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

    @Test func reattachAppendsOutputPastTheSavedOffsetUnseen() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        let all = Self.a + Self.b + Self.c
        second.events(.frame(Self.position(0, all.count)))
        second.events(.frame(.replay(all)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.unseenReplay(Self.c, from: 0)])
    }

    @Test func reattachWithNothingMissedSendsNothingToTheSurface() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        let all = Self.a + Self.b
        second.events(.frame(Self.position(0, all.count)))
        second.events(.frame(.replay(all)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    @Test func reattachWithOnlyTheTailAppendsIt() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        let since = Self.a.count + Self.b.count
        second.events(.frame(Self.position(since, since + Self.c.count)))
        second.events(.frame(.replay(Self.c)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.unseenReplay(Self.c, from: 0)])
        harness.bridge.reattach(role: .controller)
        #expect(try await harness.nextOpen().since == UInt64(since + Self.c.count))
    }

    /// The front of a joined reply is mid-sequence on purpose: the surface's
    /// parser is still inside the string the drop cut.
    @Test func joinedReplyIsNotTrimmedAtAStringTerminator() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        let since = Self.a.count + Self.b.count
        let tail = Data("QUJD\u{07}".utf8) + Self.c
        second.events(.frame(Self.position(since, since + tail.count)))
        second.events(.frame(.replay(tail)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.unseenReplay(tail, from: 0)])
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
        #expect(harness.sink.calls == [.unseenReplay(Self.gap + kept, from: Self.gap.count)])
    }

    @Test func wrappedBufferStillHoldingTheOffsetMarksOnlyTheTail() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        // The buffer lost A's first 5 bytes but still holds the saved offset.
        let kept = (Self.a + Self.b).dropFirst(5) + Self.c
        second.events(.frame(Self.position(5, 5 + kept.count)))
        second.events(.frame(.replay(Data(kept))))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.unseenReplay(Self.c, from: 0)])
    }

    @Test func aGapDropsTheRestOfAStringPayload() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        // A buffer that wrapped past the saved offset, into an OSC payload:
        // the rest of the payload is skipped.
        let tail = Data("QUJD\u{07}".utf8)
        let since = Self.a.count + Self.b.count
        let start = since + 2
        let replay = tail + Self.c
        second.events(.frame(Self.position(start, start + replay.count, truncated: true)))
        second.events(.frame(.replay(replay)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.unseenReplay(Self.gap + Self.c, from: Self.gap.count)])
    }

    @Test func serverWithoutPositionsStillResets() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        let all = Self.a + Self.b + Self.c
        second.events(.frame(.replay(all)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Self.reset + all)])
    }

    @Test func sincePastTheEndStillResets() async throws {
        let harness = Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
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

    struct JoinCase: Sendable, CustomTestStringConvertible {
        var since: UInt64? = 10
        var sentSavedOffset = true
        var position: ReplayPosition?
        var received = 0
        var expected: RemoteTerminalBridge.ReplayJoin
        var testDescription: String

        static func at(_ start: UInt64, truncated: Bool = false) -> ReplayPosition {
            ReplayPosition(start: start, end: start, truncated: truncated, droppedBytes: 0)
        }

        static let all: [JoinCase] = [
            JoinCase(sentSavedOffset: false, position: at(0), received: 10, expected: .rebuild, testDescription: "first attach"),
            JoinCase(since: nil, position: at(0), received: 10, expected: .rebuild, testDescription: "since disabled"),
            JoinCase(position: nil, received: 10, expected: .rebuild, testDescription: "no position"),
            JoinCase(position: at(10), expected: .append(skip: 0), testDescription: "nothing missed"),
            JoinCase(position: at(10), received: 5, expected: .append(skip: 0), testDescription: "tail"),
            JoinCase(position: at(4), received: 6, expected: .append(skip: 6), testDescription: "older helper, nothing missed"),
            JoinCase(position: at(4), received: 9, expected: .append(skip: 6), testDescription: "older helper, tail"),
            JoinCase(since: 0, position: at(0), received: 3, expected: .append(skip: 0), testDescription: "nothing printed before"),
            JoinCase(position: at(12, truncated: true), received: 5, expected: .gap, testDescription: "wrapped past since"),
            JoinCase(position: at(12), received: 5, expected: .gap, testDescription: "wrapped, not reported"),
            JoinCase(position: at(4), received: 5, expected: .rebuild, testDescription: "ends before since"),
            JoinCase(position: at(8, truncated: true), received: 9, expected: .rebuild, testDescription: "contradictory"),
        ]
    }

    @Test(arguments: JoinCase.all)
    func joinDecidesFromThePosition(_ policy: JoinCase) {
        #expect(RemoteTerminalBridge.join(since: policy.since, sentSavedOffset: policy.sentSavedOffset, position: policy.position, received: policy.received) == policy.expected)
    }

    @Test func gapPrefixChangesNoInputMode() {
        var tracker = OutputModeTracker()
        tracker.feed(Data("\u{1B}[?1049h\u{1B}[?2004h\u{1B}[?1006h\u{1B}[?1h\u{1B}=\u{1B}[>5u\u{1B}[>4;2m".utf8))
        let before = tracker
        tracker.feed(RemoteTerminalBridge.gapPrefix)
        #expect(tracker.modes == before.modes)
        #expect(tracker.alternateScreenActive)
        #expect(tracker.alternateKitty == before.alternateKitty)
        #expect(tracker.modifyOtherKeys == 2)
    }

    /// The attach starts while the surface is being given the bytes, so they
    /// must be counted already.
    @Test func outputDeliveredAsAnAttachStartsIsNotDrawnTwice() async throws {
        let harness = Harness()
        let first = try await harness.start()
        first.events(.frame(Self.position(0, 0)))
        first.events(.frame(.replayEnd))
        harness.sink.onReceive = { [bridge = harness.bridge, sink = harness.sink] _ in
            sink.onReceive = nil
            bridge.attachNowForTesting(role: .controller)
        }
        first.events(.frame(.output(Self.b)))
        let second = try await harness.nextOpen()
        #expect(second.since == UInt64(Self.b.count))
        second.events(.frame(Self.position(0, Self.b.count)))
        second.events(.frame(.replay(Self.b)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls.filter { $0 != .discard } == [.receive(Self.b)])
    }

    /// A Tab never shown whose surface dropped its oldest output, then a drop.
    @Test func cleanReplayAfterADropStillResets() async throws {
        let (harness, first) = try await Self.cutScreen()
        first.events(.ended(RemoteTerminalBridgeTests.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == 0)
        harness.sink.reset()
        second.events(.frame(Self.position(0, Self.a.count)))
        second.events(.frame(.replay(Self.a)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Self.reset + Self.a)])
    }

    /// A Tab never shown gets the modes the server's buffer lost.
    @Test func cleanReplayAssertsTheModesTheTabSaw() async throws {
        let harness = Harness()
        let first = try await harness.start()
        first.events(.frame(Self.position(0, 0)))
        first.events(.frame(.replayEnd))
        let modes = Data("\u{1B}[?2004h".utf8)
        first.events(.frame(.output(modes + Data(count: RemoteTerminalBridge.detachedOutputCap + 1))))
        harness.bridge.surfaceAttached()
        let second = try await harness.nextOpen()
        harness.sink.reset()
        let end = modes.count + RemoteTerminalBridge.detachedOutputCap + 1
        second.events(.frame(Self.position(end - 3, end, truncated: true)))
        second.events(.frame(.replay(Data("abc".utf8))))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Self.reset + Data("abc".utf8) + modes)])
    }

    /// A restored observer whose held replay is dropped before it was drawn.
    @Test func savedModesSurviveADroppedHold() async throws {
        var tracker = OutputModeTracker()
        tracker.feed(Data("\u{1B}[?2004h".utf8))
        let modes = try #require(tracker.savedModes)
        let sink = RecordingRemoteSink()
        let channel = FakeRemoteChannel()
        let bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: .attach(terminalID: "t1", role: .observer), channel: channel, clock: TestClock(), savedModes: modes)
        bridge.setSink(sink)
        bridge.start()
        bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        for drawn in [false, true] {
            let open = try #require(await channel.opens.next())
            open.events(.frame(Self.position(20, 23)))
            open.events(.frame(.replay(Data("abc".utf8))))
            open.events(.frame(.replayEnd))
            #expect(sink.calls.isEmpty)
            #expect(bridge.persistedModes == modes)
            if drawn { bridge.observerLayoutSettled() } else { bridge.reattach(role: .observer) }
        }
        #expect(sink.calls == [.discard, .replay(Self.reset + Data("\u{1B}[?2004habc".utf8))])
        #expect(bridge.persistedModes == modes)
    }

    @Test func savedModesPastTheEndAreIgnored() async throws {
        var tracker = OutputModeTracker()
        tracker.skip(to: 500)
        tracker.feed(Data("\u{1B}[?2004h".utf8))
        let sink = RecordingRemoteSink()
        let channel = FakeRemoteChannel()
        let bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: .attach(terminalID: "t1", role: .controller), channel: channel, clock: TestClock(), savedModes: tracker.savedModes)
        bridge.setSink(sink)
        bridge.start()
        bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        let open = try #require(await channel.opens.next())
        open.events(.frame(Self.position(0, Self.a.count)))
        open.events(.frame(.replay(Self.a)))
        open.events(.frame(.replayEnd))
        #expect(sink.calls == [.discard, .replay(Self.a)])
        #expect(bridge.persistedModes == nil)
    }

    @Test func surfaceAttachedDuringTheBackoffAsksForACleanReplay() async throws {
        let (harness, first) = try await Self.cutScreen()
        first.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        harness.bridge.surfaceAttached()
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(try await harness.nextOpen().since == 0)
    }

    /// A new, empty surface has nothing for a reply to follow.
    @Test func aReplacedSurfaceAsksForACleanReplay() async throws {
        let harness = Harness()
        harness.bridge.surfaceAttached()
        let first = try await harness.start()
        first.events(.frame(Self.position(0, Self.a.count)))
        first.events(.frame(.replay(Self.a)))
        first.events(.frame(.replayEnd))
        harness.bridge.surfaceAttached()
        harness.bridge.reattach(role: .controller)
        let second = try await harness.nextOpen()
        #expect(second.since == 0)
        second.events(.frame(Self.position(0, Self.a.count)))
        second.events(.frame(.replay(Self.a)))
        second.events(.frame(.replayEnd))
        harness.bridge.reattach(role: .controller)
        #expect(try await harness.nextOpen().since == UInt64(Self.a.count))
    }

    /// Joins keep the count of what an unattached surface holds, so several
    /// short streams still reach the cap.
    @Test func joinsKeepCountingUnattachedOutput() async throws {
        let harness = Harness()
        let half = RemoteTerminalBridge.detachedOutputCap / 2 + 1
        let first = try await harness.start()
        first.events(.frame(Self.position(0, 0)))
        first.events(.frame(.replayEnd))
        first.events(.frame(.output(Data(count: half))))
        harness.bridge.reattach(role: .controller)
        let second = try await harness.nextOpen()
        #expect(second.since == UInt64(half))
        second.events(.frame(Self.position(half, half)))
        second.events(.frame(.replayEnd))
        second.events(.frame(.output(Data(count: half))))
        harness.bridge.reattach(role: .controller)
        #expect(try await harness.nextOpen().since == 0)
    }

    static func cutScreen() async throws -> (Harness, FakeRemoteChannel.Open) {
        let harness = Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let first = try await harness.start()
        first.events(.frame(position(0, 0)))
        first.events(.frame(.replayEnd))
        first.events(.frame(.output(Data(count: RemoteTerminalBridge.detachedOutputCap + 1))))
        return (harness, first)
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

    // MARK: - The clipboard

    static let copy = RemoteTerminalBridgeTests.copy

    @Test func aReconnectPassesOnACopyItNeverDrew() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        let since = Self.a.count + Self.b.count
        let missed = Self.copy + Self.c
        second.events(.frame(Self.position(since, since + missed.count)))
        second.events(.frame(.replay(missed)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.unseenReplay(missed, from: 0)])
    }

    @Test func aGapPassesOnACopyItNeverDrew() async throws {
        let harness = Harness()
        let second = try await Self.drewAAndB(harness)
        let start = Self.a.count + Self.b.count + 40
        let kept = Self.copy + Self.c
        second.events(.frame(Self.position(start, start + kept.count, truncated: true)))
        second.events(.frame(.replay(kept)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.unseenReplay(Self.gap + kept, from: Self.gap.count)])
    }

    /// Cut at every byte of the copy, with a whole one behind it.
    @Test func aCopyCutByADropIsFinishedByTheReconnect() async throws {
        for cut in 1..<Self.copy.count {
            let harness = Harness()
            let first = try await harness.start()
            first.events(.frame(Self.position(0, 0)))
            first.events(.frame(.replayEnd))
            first.events(.frame(.output(Data(Self.copy.prefix(cut)))))
            harness.bridge.reattach(role: .controller)
            let second = try await harness.nextOpen()
            #expect(second.since == UInt64(cut))
            harness.sink.reset()
            let rest = Data(Self.copy.dropFirst(cut)) + Self.copy
            second.events(.frame(Self.position(cut, cut + rest.count)))
            second.events(.frame(.replay(rest)))
            second.events(.frame(.replayEnd))
            #expect(harness.sink.calls == [.unseenReplay(rest, from: 0)], "\(cut)")
        }
    }

    /// A reply that holds the offset but can't be joined: it says that output
    /// was dropped though it starts before the offset.
    @Test func aRebuildWithoutCopiesStillRingsOnlyTheUnseenPart() async throws {
        let before = Data("x\u{07}".utf8), after = Data("\u{07}y".utf8), text = Data("mn".utf8)
        // The offset at every byte: beside and inside the copies, and inside a character.
        let all = before + Self.copy + Data("é".utf8) + text + Self.copy + after + Self.copy
        let expected = Self.reset + before + Data("é".utf8) + text + after
        for since in before.count...(all.count - Self.copy.count - after.count) {
            let harness = Harness()
            let first = try await harness.start()
            first.events(.frame(Self.position(0, 0)))
            first.events(.frame(.replayEnd))
            first.events(.frame(.output(Data(all.prefix(since)))))
            harness.bridge.reattach(role: .controller)
            let second = try await harness.nextOpen()
            #expect(second.since == UInt64(since))
            harness.sink.reset()
            second.events(.frame(Self.position(0, all.count, truncated: true)))
            second.events(.frame(.replay(all)))
            second.events(.frame(.replayEnd))
            guard harness.sink.calls.count == 2, case .unseenReplay(let data, let from) = harness.sink.calls[1] else {
                Issue.record("\(since): \(harness.sink.calls)")
                continue
            }
            #expect(data == expected, "\(since)")
            #expect(data.prefix(from).filter { $0 == 0x07 }.count == 1, "\(since)")
            #expect(data.dropFirst(from).filter { $0 == 0x07 }.count == 1, "\(since)")
        }
    }

    @Test func theUnseenPartMovesWithTheCopies() {
        func moved(_ front: String, _ rest: String) -> [String]? {
            let (data, from) = RemoteTerminalBridge.withoutClipboard(Data((front + rest).utf8), unseenFrom: front.utf8.count)
            return from.map { [String(decoding: data.prefix($0), as: UTF8.self), String(decoding: data.dropFirst($0), as: UTF8.self)] }
        }
        let copy = "\u{1B}]52;c;b2xk\u{07}"
        #expect(moved("a" + copy, "b" + copy + "c") == ["a", "bc"])
        #expect(moved("a\u{1B}]52;c;b2", "xk\u{07}b") == ["a", "b"])
        #expect(moved("a\u{1B}]52;c;b2xk\u{1B}", "\\b") == ["a", "b"])
        // What follows starts as the copy does.
        #expect(moved("a\u{1B}]5", "2;c;b2xk\u{07}\u{1B}]9;hi\u{07}") == ["a", "\u{1B}]9;hi\u{07}"])
        // Inside another sequence, which stays.
        #expect(moved(copy + "\u{1B}]9;h", "i\u{07}") == ["\u{1B}]9;h", "i\u{07}"])
        // Nothing but copies is new.
        #expect(moved("a", copy) == nil)
        #expect(moved("a\u{1B}]52;c;", "b2xk\u{07}") == nil)
        // The live output ends this one.
        #expect(moved(copy + "a", "b\u{1B}]52;c;b2") == ["a", "b\u{1B}]52;c;b2"])
    }

    @Test func aReplayWithoutCopiesKeepsTheOffset() async throws {
        let harness = Harness()
        let first = try await harness.start()
        let all = Self.a + Self.copy + Self.b
        first.events(.frame(Self.position(0, all.count)))
        first.events(.frame(.replay(all)))
        first.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Self.a + Self.b)])
        first.events(.frame(.output(Self.copy)))
        harness.bridge.reattach(role: .controller)
        #expect(try await harness.nextOpen().since == UInt64(all.count + Self.copy.count))
    }

    /// With and without a position from the server.
    @Test(arguments: [false, true], ["\u{07}", "\u{1B}\\"])
    func aReplayCutAnywhereInACopyRunsItOnce(positioned: Bool, end: String) async throws {
        let before = Data("\u{1B}[?2004hab".utf8), after = Data("cd".utf8)
        let copy = Data("\u{1B}]52;c;b2xk\(end)".utf8)
        let all = before + copy + after
        for cut in 0...all.count {
            let harness = Harness()
            let open = try await harness.start()
            if positioned { open.events(.frame(Self.position(0, cut))) }
            open.events(.frame(.replay(Data(all.prefix(cut)))))
            open.events(.frame(.replayEnd))
            open.events(.frame(.output(Data(all.dropFirst(cut)))))
            let drawn = harness.sink.calls.reduce(into: Data()) { data, call in
                switch call {
                case .replay(let part), .receive(let part): data.append(part)
                default: break
                }
            }
            let runs = cut < before.count + copy.count
            #expect(drawn == before + (runs ? copy : Data()) + after, "\(cut)")
        }
    }
}
