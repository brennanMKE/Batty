// RemoteMissedAlertTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

/// What a remote terminal rang with while Batty was closed (#1008).
nonisolated struct RemoteMissedAlertTests {
    typealias Base = RemoteTerminalBridgeFixtures
    static let bell = "\u{07}"
    static let done = "\u{1B}]9;done\u{07}"
    static let printed = Date(timeIntervalSince1970: 1_000)

    final class Harness: @unchecked Sendable {
        let channel = FakeRemoteChannel()
        let sink = RecordingRemoteSink()
        let clock = TestClock(now: Date(timeIntervalSince1970: 5_000))
        let reports = AsyncMailbox<MissedAlertReport>()
        let outcomes = AsyncMailbox<RemoteListenOutcome>()
        let bridge: RemoteTerminalBridge

        init(reportedTo: UInt64?, savedModes: SavedTerminalModes? = nil, lastOutputAt: Date? = printed) {
            let reports = reports
            bridge = RemoteTerminalBridge(
                tabID: UUID(), server: Base.server, request: .restore(terminalID: "t1", savedRole: .controller), channel: channel, clock: clock,
                clientName: BelfryTerminalTags.clientName(for: .prod), savedModes: savedModes, alertsReportedTo: reportedTo, onMissedAlerts: { reports.put($0) })
            bridge.setSink(sink)
            var info = Base.info()
            info.lastOutputAt = lastOutputAt
            channel.reply(Base.serving([info], capabilities: Base.offered))
        }

        func nextOpen() async throws -> FakeRemoteChannel.Open {
            let open = try #require(await channel.opens.next())
            await bridge.pendingAttach?.value
            return open
        }

        func listen() async throws -> FakeRemoteChannel.Open {
            bridge.start()
            bridge.listen { [outcomes] in outcomes.put($0) }
            return try await nextOpen()
        }

        func show() async throws -> FakeRemoteChannel.Open {
            bridge.start()
            bridge.handleResize(Base.grid)
            return try await nextOpen()
        }
    }

    private static func missed(_ body: String, at date: Date = printed) -> MissedAlertReport {
        .answered(MissedAlerts(.notification(title: "", body: body), at: date))
    }

    private static func position(after text: String) -> UInt64 { UInt64(text.utf8.count) }

    private func output(_ text: String) -> GatewayStreamEvent { .frame(.output(Data(text.utf8))) }

    // MARK: - A Tab that hasn't been shown

    @Test func alertsPastTheSavedPositionAreReportedOnce() async throws {
        let old = "$ make" + Self.bell + Self.done
        let harness = Harness(reportedTo: Self.position(after: old))
        let open = try await harness.listen()
        #expect(open.since == 0)
        open.replay(old + "working\u{1B}]9;first\u{07}" + Self.bell + "\u{1B}]9;ask\u{07} ")
        guard case .answered(let missed?)? = harness.reports.buffered.first else {
            Issue.record("nothing was reported")
            return
        }
        #expect(missed.notification == .init(title: "", body: "ask", at: Self.printed))
        #expect(missed.bellAt == Self.printed)
        #expect(harness.reports.buffered.count == 1)
        #expect(harness.bridge.takeAlerts().isEmpty)
        #expect(harness.sink.calls.isEmpty)
    }

    @Test func alertsBeforeItStayQuiet() async throws {
        let old = "$ " + Self.done + Self.bell
        let harness = Harness(reportedTo: Self.position(after: old))
        try await harness.listen().replay(old + "more output")
        #expect(harness.reports.buffered == [.answered(nil)])
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    /// The first launch after the update: the layout has no position yet.
    @Test func noSavedPositionReportsNothingAndGetsOne() async throws {
        let harness = Harness(reportedTo: nil)
        #expect(harness.bridge.persistedAlertPosition == nil)
        let text = "$ " + Self.done + Self.bell
        try await harness.listen().replay(text)
        #expect(harness.reports.buffered.isEmpty)
        #expect(harness.bridge.takeAlerts().isEmpty)
        #expect(harness.bridge.persistedAlertPosition == Self.position(after: text))
    }

    /// Over four launches, each alert rings in one of them.
    @Test func nothingIsReportedAgainAfterTheNextRelaunch() async throws {
        var text = "$ " + Self.done
        var saved: UInt64? = Self.position(after: text)
        for launch in 0..<4 {
            text += "work\u{1B}]9;n\(launch)\u{07}\u{1B}]0;title"
            let harness = Harness(reportedTo: saved)
            let open = try await harness.listen()
            open.replay(text)
            #expect(harness.reports.buffered == [Self.missed("n\(launch)")])
            // Rings while Batty runs; the title's end is no bell.
            text += "\u{07}\u{1B}]9;live\u{07}"
            open.events(output("\u{07}\u{1B}]9;live\u{07}"))
            #expect(harness.bridge.takeAlerts() == [.notification(title: "", body: "live")])
            if launch.isMultiple(of: 2) { harness.bridge.noteAlertsHeard() }
            saved = harness.bridge.persistedAlertPosition
            #expect(saved == Self.position(after: text))
        }
        let last = Harness(reportedTo: saved)
        try await last.listen().replay(text)
        #expect(last.reports.buffered == [.answered(nil)])
    }

    /// The layout was saved inside a sequence: read alone, the rest of a title
    /// would ring.
    @Test(arguments: 1..<13)
    func aPositionInsideASequenceGoesBackToItsStart(cut: Int) async throws {
        let title = Array("\u{1B}]0;my title\u{07}")
        let before = "$ " + Self.done
        let harness = Harness(reportedTo: 0)
        let open = try await harness.listen()
        open.replay(before + String(title[..<cut]))
        harness.bridge.noteAlertsHeard()
        #expect(harness.bridge.persistedAlertPosition == Self.position(after: before))

        let next = Harness(reportedTo: harness.bridge.persistedAlertPosition)
        try await next.listen().replay(before + String(title) + "\u{1B}]9;ask\u{07}")
        #expect(next.reports.buffered == [Self.missed("ask")])
    }

    /// The saved modes lie past the last alert, or before it.
    @Test(arguments: [4, 40] as [Int])
    func itAsksFromTheLowerOfTheTwoPositions(reported: Int) async throws {
        let modes = RemoteTerminalBridgeListenTests.modes(at: 20)
        let harness = Harness(reportedTo: UInt64(reported), savedModes: modes)
        let open = try await harness.listen()
        #expect(open.since == UInt64(min(20, reported)))
        // Before the modes, their old value isn't read again.
        let start = min(20, reported)
        let filler = String(repeating: "x", count: 60 - start - 8 - 5)
        open.replay("\u{1B}[?2004l" + filler + "\u{1B}]9;a" + "\u{07}", start: UInt64(start))
        #expect(harness.reports.buffered == [Self.missed("a")])
        if reported == 4 { #expect(harness.bridge.persistedModes == modes) }
    }

    /// The server counts anew.
    @Test func aPositionPastTheEndIsIgnored() async throws {
        let harness = Harness(reportedTo: 900)
        try await harness.listen().replay("$ " + Self.done)
        #expect(harness.reports.buffered == [.answered(nil)])
        #expect(harness.bridge.persistedAlertPosition == Self.position(after: "$ " + Self.done))
    }

    /// So do the modes, which then follow the new count.
    @Test func modesPastTheEndFollowTheNewCount() async throws {
        let harness = Harness(reportedTo: 900, savedModes: RemoteTerminalBridgeListenTests.modes(at: 900))
        let open = try await harness.listen()
        open.replay("$ ")
        open.events(output("\u{1B}[?1004h"))
        #expect(harness.bridge.persistedModes.map { OutputModeTracker($0).modes[1004] } == true)
    }

    @Test func whatTheServerDroppedIsSkipped() async throws {
        let harness = Harness(reportedTo: 10)
        let open = try await harness.listen()
        // Starts inside a title.
        open.replay("tle\u{07}\n" + Self.done, start: 500)
        #expect(harness.reports.buffered == [Self.missed("done")])
    }

    @Test func aStreamThatBreaksOffReportsOnTheNextOne() async throws {
        let harness = Harness(reportedTo: 0)
        let open = try await harness.listen()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 60, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replay(Data(Self.done.utf8))))
        open.events(.ended(Base.lost, terminal: nil))
        #expect(await harness.outcomes.next() == .unreachable)
        #expect(harness.reports.buffered == [.waits])
        #expect(harness.bridge.persistedAlertPosition == 0, "nobody was told yet")
        harness.bridge.listen { _ in }
        let next = try await harness.nextOpen()
        next.replay(Self.done)
        #expect(harness.reports.buffered == [.waits, Self.missed("done")])
    }

    @Test func aReconnectStillRingsOnceAsBefore() async throws {
        let harness = Harness(reportedTo: 0)
        let open = try await harness.listen()
        open.replay("$ ")
        open.events(.ended(Base.lost, terminal: nil))
        try #require(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        try await harness.nextOpen().replay(Self.done, start: 2)
        #expect(harness.bridge.takeAlerts() == [.notification(title: "", body: "done")])
        #expect(harness.reports.buffered == [.answered(nil)])
    }

    @Test(arguments: [nil, Date(timeIntervalSince1970: 9_000)] as [Date?])
    func theTimeIsNeverLaterThanNow(lastOutputAt: Date?) async throws {
        let harness = Harness(reportedTo: 0, lastOutputAt: lastOutputAt)
        try await harness.listen().replay(Self.done)
        #expect(harness.reports.buffered == [Self.missed("done", at: Date(timeIntervalSince1970: 5_000))])
    }

    // MARK: - A Tab that is shown at once

    @Test func theScreenIsStillRebuiltInFullAndQuietly() async throws {
        let old = "$ make" + Self.done
        let harness = Harness(reportedTo: Self.position(after: old))
        let open = try await harness.show()
        #expect(open.since == 0)
        let text = old + "more" + Self.bell
        open.replay(text)
        #expect(harness.sink.calls == [.discard, .replay(Data(text.utf8))])
        #expect(harness.reports.buffered == [.answered(MissedAlerts(.bell, at: Self.printed))])
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    /// Told while it listened, so the showing, which reads it all again, says nothing.
    @Test func theShowingReportsNothingAgain() async throws {
        let harness = Harness(reportedTo: 0)
        let open = try await harness.listen()
        open.replay(Self.done)
        harness.bridge.handleResize(Base.grid)
        let history = try await harness.nextOpen()
        history.replay(Self.done)
        #expect(harness.reports.buffered == [Self.missed("done")])
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    // MARK: - A terminal that ended meanwhile

    @Test func aTerminalThatEndedWhileAwayIsHeardBeforeItIsShown() async throws {
        let old = "$ make" + Self.bell
        let text = old + Self.done
        let harness = Harness(reportedTo: Self.position(after: old))
        harness.channel.reply(RemoteTerminalEndedOutputTests.server(kept: Data(text.utf8), end: Self.position(after: text)))
        harness.bridge.start()
        harness.bridge.listen { [outcomes = harness.outcomes] in outcomes.put($0) }
        #expect(await harness.outcomes.next() == .over)
        // This fake server's list has no time.
        #expect(harness.reports.buffered == [Self.missed("done", at: Date(timeIntervalSince1970: 5_000))])
        #expect(harness.bridge.persistedAlertPosition == Self.position(after: text))
        #expect(harness.sink.calls.isEmpty)
        // Shown: drawn, and quiet.
        harness.bridge.handleResize(Base.grid)
        await harness.bridge.pendingAttach?.value
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.discard, .replay(Data(text.utf8))])
        #expect(harness.reports.buffered.count == 1)
        #expect(harness.bridge.takeAlerts().isEmpty)

        // The next launch doesn't even read it.
        let next = Harness(reportedTo: harness.bridge.persistedAlertPosition)
        next.channel.reply(RemoteTerminalEndedOutputTests.server(kept: Data(text.utf8), end: Self.position(after: text)))
        next.bridge.start()
        next.bridge.listen { [outcomes = next.outcomes] in outcomes.put($0) }
        #expect(await next.outcomes.next() == .over)
        #expect(next.reports.buffered == [.answered(nil)])
        #expect(!next.channel.calls.buffered.contains { if case .rawOutput = $0 { true } else { false } })
    }

    @Test func theTimeOfOneThatEndedIsThatOfItsLastOutput() async throws {
        let harness = Harness(reportedTo: 0)
        harness.channel.reply { call in
            var info = Base.info(state: .exited(code: 0))
            guard case .terminalStatuses = call else {
                return RemoteTerminalEndedOutputTests.server(kept: Data(Self.done.utf8), end: Self.position(after: Self.done))(call)
            }
            info.lastOutputAt = Self.printed
            return .success(.terminalStatuses([TerminalRecordStatus(id: "t1", state: .exited, record: TerminalRecord(info, outputOffset: Self.position(after: Self.done)), terminal: info)]))
        }
        harness.bridge.start()
        harness.bridge.listen { [outcomes = harness.outcomes] in outcomes.put($0) }
        #expect(await harness.outcomes.next() == .over)
        #expect(harness.reports.buffered == [Self.missed("done")])
    }

    @Test func aTerminalThatIsGoneAnswersToo() async throws {
        let harness = Harness(reportedTo: 0)
        harness.channel.reply(Base.serving([], capabilities: Base.offered))
        harness.bridge.start()
        harness.bridge.listen { [outcomes = harness.outcomes] in outcomes.put($0) }
        #expect(await harness.outcomes.next() == .over)
        #expect(harness.reports.buffered == [.answered(nil)])
    }
}
