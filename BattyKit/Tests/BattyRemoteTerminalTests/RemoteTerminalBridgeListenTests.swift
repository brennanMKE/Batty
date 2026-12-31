// RemoteTerminalBridgeListenTests.swift

@testable import BattyHostTestSupport
import BattyChannelCore
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

/// A restored Tab that hasn't been shown: it has its stream, and draws nothing (#1253).
nonisolated struct RemoteTerminalBridgeListenTests {
    typealias Base = RemoteTerminalBridgeTests
    typealias Requests = RemoteTerminalBridgeProgramRequestFixtures.Frames

    final class Harness: @unchecked Sendable {
        let channel = FakeRemoteChannel()
        let sink = RecordingRemoteSink()
        let clock = TestClock()
        let states = AsyncMailbox<RemoteTerminalSnapshot>()
        let outcomes = AsyncMailbox<RemoteListenOutcome>()
        let announced = AsyncMailbox<Void>()
        let links = AsyncMailbox<RemoteLinkRequest>()
        let requests = AsyncMailbox<RemoteProgramRequestEvent>()
        let bridge: RemoteTerminalBridge

        init(savedRole: TerminalRole = .controller, _ list: [TerminalInfo] = [RemoteTerminalBridgeFixtures.info()], offered: Bool = true, savedModes: SavedTerminalModes? = nil,
             controls: RemoteControlRegistry? = nil, isAgreed: Bool = false) {
            let (states, announced, links, requests) = (states, announced, links, requests)
            bridge = RemoteTerminalBridge(
                tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: .restore(terminalID: "t1", savedRole: savedRole), channel: channel, clock: clock, controls: controls,
                clientName: BelfryTerminalTags.clientName(for: .prod), savedModes: savedModes, isAgreed: isAgreed,
                onStateChange: { states.put($0) }, onLinkRequest: { links.put($0) }, onProgramRequest: { requests.put($0) }, onAlerts: { announced.put(()) })
            bridge.setSink(sink)
            serve(list, offered: offered)
        }

        func serve(_ list: [TerminalInfo], offered: Bool = true) {
            channel.reply(RemoteTerminalBridgeFixtures.serving(list, capabilities: offered ? RemoteTerminalBridgeFixtures.offered : []))
        }

        func nextOpen() async throws -> FakeRemoteChannel.Open {
            let open = try #require(await channel.opens.next())
            await bridge.pendingAttach?.value
            return open
        }

        /// Starts to listen, and returns the first open.
        func listen() async throws -> FakeRemoteChannel.Open {
            bridge.start()
            let outcomes = outcomes
            bridge.listen { outcomes.put($0) }
            return try await nextOpen()
        }

        /// Listens, past a replay of `replay` that starts at `start`.
        func listening(_ replay: String = "", start: UInt64 = 0) async throws -> FakeRemoteChannel.Open {
            let open = try await listen()
            open.replay(replay, start: start)
            return open
        }

        /// Drops the stream and returns the next, one second later.
        func reopened(_ open: FakeRemoteChannel.Open) async throws -> FakeRemoteChannel.Open {
            open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
            try #require(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: .seconds(1)) == 1)
            return try await nextOpen()
        }

        func show() { bridge.handleResize(RemoteTerminalBridgeFixtures.grid) }
        var connection: RemoteConnectionState { bridge.snapshot.connection }
    }

    static let elsewhere = RemoteTerminalBridgeFixtures.info(controller: "MacBook Pro")
    static let held = GatewayStreamEnded.Reason.controlled

    /// Modes last changed at `offset`: bracketed paste on.
    static func modes(at offset: Int) -> SavedTerminalModes {
        var tracker = OutputModeTracker()
        tracker.feed(Data(repeating: 0x78, count: offset - 8) + Data("\u{1B}[?2004h".utf8))
        return tracker.savedModes!
    }

    // MARK: - Control

    @Test func aTabThatHadControlTakesItWithoutASize() async throws {
        let harness = Harness()
        let open = try await harness.listen()
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
        #expect(open.advertisement == RemoteTerminalBridge.controllerAdvertisement)
        #expect(harness.states.buffered.isEmpty)
        open.replay("$ ")
        #expect(harness.connection == .live(.controller))
        #expect(await harness.outcomes.next() == .live(.controller))
        #expect(harness.states.buffered.map(\.connection) == [.live(.controller)])
        #expect(harness.bridge.controlClaim == RemoteControlClaim(pin: RemoteTerminalBridgeFixtures.server.pin, terminalID: "t1", restoring: false))
    }

    @Test func noResizeIsSent() async throws {
        let harness = Harness()
        let open = try await harness.listening("$ ")
        open.events(.frame(.geometry(RemoteTerminalBridgeFixtures.grid)))
        open.events(.frame(.output(Data("x".utf8))))
        #expect(open.handle.sent.buffered.isEmpty)
    }

    @Test func aTerminalControlledElsewhereIsObserved() async throws {
        let harness = Harness([Self.elsewhere])
        let open = try await harness.listen()
        #expect(open.role == .observer)
        open.replay("$ ")
        #expect(await harness.outcomes.next() == .live(.observer))
        #expect(harness.bridge.persistedRecord?.role == .controller)
    }

    /// Somebody takes control between the list and the attach.
    @Test func aTerminalTakenMeanwhileIsObserved() async throws {
        let harness = Harness()
        let refused = try await harness.listen()
        #expect(refused.ifUncontrolled)
        refused.events(.ended(Self.held, terminal: nil))
        let open = try await harness.nextOpen()
        #expect(open.role == .observer)
        #expect(harness.states.buffered.isEmpty)
        open.replay("$ ")
        #expect(await harness.outcomes.next() == .live(.observer))
        #expect(harness.bridge.persistedRecord?.role == .controller)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func withoutIfUncontrolledItOnlyObserves() async throws {
        let harness = Harness(offered: false)
        let open = try await harness.listening()
        #expect(open.role == .observer)
        #expect(harness.bridge.persistedRecord?.role == .controller)
        harness.show()
        // As a restored Tab does at its first showing.
        #expect(try await harness.nextOpen().role == .controller)
    }

    @Test func aTabSavedAsAnObserverObserves() async throws {
        let harness = Harness(savedRole: .observer)
        let open = try await harness.listening()
        #expect(open.role == .observer)
        #expect(open.advertisement == nil)
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    @Test func anAgentsTerminalIsObserved() async throws {
        let harness = Harness([Base.slotInfo("t1", labels: ["batty.agent": "claude", "batty.name": "ios-build"])])
        let open = try await harness.listening()
        #expect(open.role == .observer)
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    /// Another program's terminal, which the user allowed the Tab (#1234).
    @Test func anAgreedTabTakesControlOnlyWhereNobodyHasIt() async throws {
        let free = Harness([RemoteAgreedTabTests.theirs()], isAgreed: true)
        let open = try await free.listening()
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
        let taken = Harness([RemoteAgreedTabTests.theirs(controller: "MacBook Pro")], isAgreed: true)
        #expect(try await taken.listening().role == .observer)
        let watching = Harness(savedRole: .observer, [RemoteAgreedTabTests.theirs()], isAgreed: true)
        #expect(try await watching.listening().role == .observer)
        #expect(watching.bridge.persistedRecord?.role == .observer)
        #expect(watching.bridge.persistedRecord?.agreed == true)
    }

    /// A program in one of our terminals started it, and says that it is Batty's.
    /// Only a Tab the user allowed for it listens.
    @Test func aStartedTerminalNeedsAnAgreedTab() async throws {
        var info = RemoteTerminalBridgeFixtures.info()
        info.parent = "t0"
        let agreed = Harness([info], isAgreed: true)
        let open = try await agreed.listening()
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
        #expect(agreed.bridge.persistedRecord?.agreed == true)
        info.controller = "MacBook Pro"
        #expect(try await Harness([info], isAgreed: true).listening().role == .observer)

        info.controller = nil
        for savedRole in [TerminalRole.controller, .observer] {
            let other = Harness(savedRole: savedRole, [info])
            other.bridge.start()
            other.bridge.listen { [outcomes = other.outcomes] in outcomes.put($0) }
            #expect(await other.outcomes.next() == .over)
            #expect(!other.bridge.givesUpPlace, "it runs")
            #expect(other.channel.opens.buffered.isEmpty)
            #expect(other.states.buffered.isEmpty)
        }
    }

    @Test func anotherTabHereKeepsControl() async throws {
        let controls = RemoteControlRegistry()
        let first = Harness(controls: controls)
        first.show()
        first.bridge.start()
        try await first.nextOpen().events(.frame(.replayEnd))
        let second = Harness(controls: controls)
        #expect(try await second.listen().role == .observer)
        #expect(first.connection == .live(.controller))
    }

    @Test func aListeningTabKeepsControlFromAnotherTabHere() async throws {
        let controls = RemoteControlRegistry()
        let first = Harness(controls: controls)
        _ = try await first.listening()
        let second = Harness(controls: controls)
        #expect(try await second.listen().role == .observer)
    }

    // MARK: - What it does with the output

    @Test func nothingReachesTheSink() async throws {
        let harness = Harness()
        let open = try await harness.listening("old\u{07}")
        open.events(.frame(.output(Data(count: RemoteTerminalBridge.backpressureChunk + 1))))
        open.events(.frame(.output(Data("\u{07}".utf8))))
        #expect(harness.sink.calls.isEmpty)
    }

    @Test func aListeningTabHasDrawnNothing() async throws {
        let harness = Harness([Self.elsewhere])
        let first = try await harness.listening("old")
        first.events(.frame(.output(Data("more".utf8))))
        #expect(harness.connection == .live(.observer))
        #expect(!harness.bridge.hasDrawnText)
        harness.serve([RemoteTerminalBridgeFixtures.info()])
        harness.show()
        let second = try await harness.nextOpen()
        #expect(!harness.bridge.hasDrawnText)
        second.replay("old")
        #expect(harness.bridge.hasDrawnText)
    }

    @Test func theFirstReplayStaysQuiet() async throws {
        let harness = Harness()
        let open = try await harness.listening("a\u{07}\u{1B}]9;done\u{07}")
        #expect(harness.announced.buffered.isEmpty)
        #expect(harness.bridge.takeAlerts().isEmpty)
        // The same from a server that doesn't say where its replay starts.
        let older = Harness()
        let unplaced = try await older.listen()
        unplaced.events(.frame(.replay(Data("a\u{07}".utf8))))
        unplaced.events(.frame(.replayEnd))
        #expect(older.announced.buffered.isEmpty)
        for (harness, open) in [(harness, open), (older, unplaced)] {
            open.events(.frame(.output(Data("b\u{07}".utf8))))
            #expect(harness.bridge.takeAlerts() == [.bell])
        }
    }

    @Test func aNotificationSplitAcrossFramesArrivesOnce() async throws {
        let harness = Harness()
        let open = try await harness.listening("$ ")
        for part in ["\u{1B}]77", "7;notify;Build;do", "ne\u{1B}", "\\"] { open.events(.frame(.output(Data(part.utf8)))) }
        #expect(harness.announced.buffered.count == 1)
        #expect(harness.bridge.takeAlerts() == [.notification(title: "Build", body: "done")])
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    @Test func aFloodKeepsOneHopPending() async throws {
        let harness = Harness()
        let open = try await harness.listening()
        for count in 0..<500 { open.events(.frame(.output(Data("\u{07}\u{1B}]9;n\(count)\u{07}".utf8)))) }
        #expect(harness.announced.buffered.count == 1)
        #expect(harness.bridge.takeAlerts() == [.bell] + (0..<5).map { .notification(title: "", body: "n\($0)") })
        open.events(.frame(.output(Data("\u{07}".utf8))))
        #expect(harness.announced.buffered.count == 1)
    }

    /// Each can post a macOS notification, so not all of a burst go through, but
    /// the last one does.
    @Test func aBurstIsLimitedAndItsLastOneArrives() async throws {
        let harness = Harness()
        let open = try await harness.listening()
        open.events(.frame(.output(Data("\u{1B}]9;a\u{07}".utf8))))
        _ = await harness.announced.next()
        #expect(harness.bridge.takeAlerts() == [.notification(title: "", body: "a")])
        for count in 0..<50 { open.events(.frame(.output(Data("\u{1B}]9;n\(count)\u{07}".utf8)))) }
        _ = await harness.announced.next()
        #expect(harness.bridge.takeAlerts() == (0..<4).map { .notification(title: "", body: "n\($0)") })
        #expect(harness.announced.buffered.isEmpty)
        try #require(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(5)) == 1)
        _ = await harness.announced.next()
        #expect(harness.bridge.takeAlerts() == [.notification(title: "", body: "n49")])
        // Nothing waits any more, and a later alert goes out at once.
        await harness.clock.advance(by: .seconds(1))
        open.events(.frame(.output(Data("\u{07}".utf8))))
        #expect(harness.announced.buffered.count == 1)
    }

    @Test func aReconnectsNewAlertsRing() async throws {
        let harness = Harness()
        let open = try await harness.listening("a\u{07}")
        open.events(.frame(.output(Data("bc".utf8))))
        let second = try await harness.reopened(open)
        #expect(second.role == .controller)
        #expect(second.since == 4)
        second.replay("\u{1B}]9;done\u{07}", start: 4)
        #expect(harness.bridge.takeAlerts() == [.notification(title: "", body: "done")])
        #expect(harness.sink.calls.isEmpty)
    }

    /// The reply starts before the offset it was asked for.
    @Test func aReconnectsOldAlertsDoNotRingAgain() async throws {
        let harness = Harness()
        let open = try await harness.listening("ab")
        open.events(.frame(.output(Data("\u{07}c".utf8))))
        #expect(harness.bridge.takeAlerts() == [.bell])
        let second = try await harness.reopened(open)
        second.replay("ab\u{07}cd")
        #expect(harness.bridge.takeAlerts().isEmpty)
        #expect(harness.announced.buffered.count == 1)
    }

    /// The front of the reply is the rest of a title, which ends with a BEL.
    @Test func afterAGapTheRestOfATitleIsNotABell() async throws {
        let harness = Harness()
        let open = try await harness.listening("ab")
        let second = try await harness.reopened(open)
        second.replay("tle\u{07}text", start: 900)
        #expect(harness.bridge.takeAlerts().isEmpty)
        second.events(.frame(.output(Data("\u{07}".utf8))))
        #expect(harness.bridge.takeAlerts() == [.bell])
    }

    @Test func itAsksFromTheSavedModesOffset() async throws {
        let harness = Harness(savedModes: Self.modes(at: 500))
        #expect(try await harness.listen().since == 500)
        #expect(try await Harness().listen().since == 0)
    }

    @Test func aRefusedSinceStartsFromZero() async throws {
        let harness = Harness(savedModes: Self.modes(at: 500))
        let refused = try await harness.listen()
        refused.events(.frame(.refusal(StreamRefusal(reason: StreamRefusalReason.sincePastEnd, message: "past"))))
        refused.events(.ended(.refused("past"), terminal: nil))
        let open = try await harness.nextOpen()
        #expect(open.since == 0)
        #expect(open.ifUncontrolled)
        open.replay("a\u{07}")
        #expect(harness.announced.buffered.isEmpty)
        #expect(harness.connection == .live(.controller))
        #expect(harness.bridge.persistedModes == nil)
    }

    @Test func theModesAreFollowedAndSaved() async throws {
        let harness = Harness(savedModes: Self.modes(at: 500))
        let open = try await harness.listening("\u{1B}[?1h", start: 500)
        #expect(harness.bridge.persistedModes?.offset == 505)
        #expect(harness.bridge.persistedModes.map { OutputModeTracker($0).modes } == [2004: true, 1: true])
        open.events(.frame(.output(Data("ab\u{1B}[?1049h".utf8))))
        #expect(harness.bridge.persistedModes?.offset == 515)
        #expect(harness.bridge.persistedModes.map { OutputModeTracker($0).alternateScreenActive } == true)
    }

    // MARK: - Failures

    static let failures: [(GatewayStreamEnded.Reason, RemoteListenOutcome)] = [
        (RemoteTerminalBridgeFixtures.lost, .unreachable), (Base.restarting, .unreachable), (.gone, .over), (.refused("no"), .later),
        (.failed(.notPaired(pin: "aa11")), .serverRefused), (.failed(.keyUnavailable(reason: "locked")), .serverRefused),
    ]

    @Test(arguments: failures.indices)
    func aFailureBeforeLiveShowsNothing(index: Int) async throws {
        let (reason, outcome) = Self.failures[index]
        let harness = Harness([Self.elsewhere])
        let open = try await harness.listen()
        open.events(.frame(.geometry(RemoteTerminalBridgeFixtures.grid)))
        open.events(.frame(.metadata(TerminalMetadata(title: "vim"))))
        open.events(.ended(reason, terminal: nil))
        #expect(await harness.outcomes.next() == outcome)
        // Only a terminal that is over says so, in the Tab's icon.
        #expect(harness.states.buffered.map(\.isKnownOver) == (reason == .gone ? [true] : []))
        #expect(harness.bridge.snapshot.isKnownOver == (reason == .gone))
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.connection == .connecting)
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.bridge.controlClaim == nil)
        #expect(harness.bridge.persistedRecord?.role == .controller)
        harness.serve([RemoteTerminalBridgeFixtures.info()])
        harness.show()
        let shown = try await harness.nextOpen()
        #expect(shown.role == .controller)
        shown.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard])
    }

    @Test func aListThatFailsShowsNothing() async throws {
        let answers: [(GatewayCallError?, [TerminalInfo], RemoteListenOutcome)] = [
            (.transport(domain: NSURLErrorDomain, code: -1001, message: "timed out"), [], .unreachable),
            (.notPaired(pin: "aa11"), [], .serverRefused),
            // Another program's, which runs.
            (nil, [RemoteTerminalBridgeFixtures.info(client: "other")], .over),
        ]
        for (error, list, outcome) in answers {
            let harness = Harness(list)
            if let error { harness.channel.reply { _ in .failure(error) } }
            harness.bridge.start()
            harness.bridge.listen { [outcomes = harness.outcomes] in outcomes.put($0) }
            #expect(await harness.outcomes.next() == outcome)
            #expect(harness.states.buffered.isEmpty)
            #expect(!harness.bridge.snapshot.isKnownOver)
            #expect(harness.channel.opens.buffered.isEmpty)
        }
    }

    @Test func aTabFoundOverSaysSoOnceAndNeverOnceClosed() {
        let harness = Harness()
        harness.bridge.noteFoundOver()
        harness.bridge.noteFoundOver()
        #expect(harness.states.buffered.map(\.isKnownOver) == [true])
        let closed = Harness()
        closed.bridge.close()
        let before = closed.states.buffered.count
        closed.bridge.noteFoundOver()
        #expect(closed.states.buffered.count == before)
    }

    enum Over: CaseIterable { case exited, notListed, refusedAsGone }

    /// Its icon says that it ended, and nothing else changes until it is shown (#1303).
    @Test(arguments: Over.allCases)
    func aTabFoundOverWhileItTriesToListenSaysSo(over: Over) async throws {
        let harness = Harness(over == .exited ? [RemoteTerminalBridgeFixtures.info(state: .exited(code: 1))] : over == .notListed ? [] : [RemoteTerminalBridgeFixtures.info()])
        if over == .refusedAsGone {
            let open = try await harness.listen()
            open.events(.ended(.gone, terminal: nil))
        } else {
            harness.bridge.start()
            harness.bridge.listen { [outcomes = harness.outcomes] in outcomes.put($0) }
        }
        #expect(await harness.outcomes.next() == .over)
        #expect(harness.states.buffered.map(\.isKnownOver) == [true])
        #expect(harness.states.buffered.map(\.connection) == [.connecting])
        #expect(harness.bridge.givesUpPlace)
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    /// What was said of it was wrong or out of date: it runs. Its first showing
    /// connects again, and closing it leaves its place in a running Project.
    @Test func aTabThatGoesLiveWhileItListensIsNoLongerOver() async throws {
        let harness = Harness([Self.elsewhere])
        harness.bridge.noteFoundOver()
        _ = try await harness.listening("$ ")
        #expect(harness.connection == .live(.observer))
        #expect(!harness.bridge.givesUpPlace)
        harness.serve([RemoteTerminalBridgeFixtures.info()])
        harness.show()
        _ = try await harness.nextOpen()
        #expect(harness.connection == .connecting)
        #expect(!harness.bridge.snapshot.isKnownOver)
    }

    @Test func aTabThatGoesLiveWhenShownIsNoLongerOver() async throws {
        let harness = Harness([])
        harness.bridge.start()
        harness.bridge.listen { [outcomes = harness.outcomes] in outcomes.put($0) }
        #expect(await harness.outcomes.next() == .over)
        #expect(harness.bridge.givesUpPlace)
        harness.serve([RemoteTerminalBridgeFixtures.info()])
        harness.show()
        try await harness.nextOpen().replay("$ ")
        #expect(harness.connection == .live(.controller))
        #expect(!harness.bridge.givesUpPlace)
    }

    // MARK: - Requests

    @Test func aProgramRequestIsTakenAndAnswered() async throws {
        let harness = Harness()
        let open = try await harness.listening()
        open.events(.frame(Requests.request("r1")))
        open.events(.frame(Requests.proceed("r1")))
        guard case .ready(let request)? = await harness.requests.next() else {
            Issue.record("no request")
            return
        }
        #expect(harness.bridge.claimProgramRequest(request.key))
        harness.bridge.answerProgramRequest(request.key, Data("{}".utf8))
        #expect(RemoteTerminalBridgeLinkRequestFixtures.replies(open.handle).map(\.answer) == [.received, .done])
    }

    @Test func aLinkRequestIsTaken() async throws {
        let harness = Harness()
        let open = try await harness.listening()
        open.events(.frame(RemoteTerminalBridgeLinkRequestTests.request()))
        #expect(await harness.links.next()?.url.absoluteString == "https://example.com/a")
        harness.bridge.answerLinkRequest("r1", .opened)
        #expect(RemoteTerminalBridgeLinkRequestFixtures.replies(open.handle) == [ClientRequestReply(id: "r1", answer: .opened)])
    }

    // MARK: - The end

    @Test(arguments: [true, false])
    func aProgramThatEndsUnseenKeepsItsTabAndOutput(listsAsEnded: Bool) async throws {
        let harness = Harness()
        let open = try await harness.listening("$ make")
        let output = Data("$ make\r\nerror\r\n".utf8)
        harness.channel.reply(RemoteTerminalEndedOutputTests.server(kept: output, end: UInt64(output.count)))
        if listsAsEnded {
            open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
            try #require(await harness.clock.waitForSleepers(1))
            #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        } else {
            open.events(.frame(.exited(code: 1, runtimeMilliseconds: 5)))
        }
        #expect(await harness.states.next { $0.endedOutput != nil }?.connection == .ended(exitCode: 1))
        #expect(harness.sink.calls == [.discard, .replay(output)])
        // Showing it asks for nothing and draws nothing again.
        harness.show()
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.connection == .ended(exitCode: 1))
        #expect(harness.sink.calls.count == 2)
    }

    /// The layout keeps a Tab until its end was on screen.
    @Test(arguments: [GatewayStreamEnded.Reason.gone, Base.detached, Base.displaced])
    func anEndStaysInTheLayoutUntilItIsSeen(_ reason: GatewayStreamEnded.Reason) async throws {
        let harness = Harness()
        let open = try await harness.listening()
        open.events(.ended(reason, terminal: nil))
        guard case .stopped = harness.connection else { Issue.record("\(harness.connection)"); return }
        let record = try #require(harness.bridge.persistedRecord)
        #expect(record.terminalID == "t1")
        // Someone took control away on purpose, so a relaunch doesn't take it back.
        #expect(record.role == (reason == .gone ? .controller : .observer))
        harness.bridge.setOnScreen(true)
        #expect(harness.bridge.persistedRecord == nil)
        harness.bridge.setOnScreen(false)
        #expect(harness.bridge.persistedRecord == nil)
    }

    // MARK: - The first showing (a Tab in control: `RemoteTerminalBridgeShowTests`)

    @Test func showingDrawsEverythingThenResizesOnce() async throws {
        let harness = Harness([Self.elsewhere], savedModes: Self.modes(at: 500))
        let first = try await harness.listening("\u{1B}[?1h", start: 500)
        harness.serve([RemoteTerminalBridgeFixtures.info()])
        harness.show()
        let second = try await harness.nextOpen()
        #expect(first.handle.closed.buffered == [true])
        #expect(first.handle.sent.buffered.isEmpty)
        #expect(second.role == .controller)
        #expect(second.ifUncontrolled)
        #expect(second.since == 0)
        second.replay("tail", start: 501)
        #expect(second.handle.sent.buffered == [.resize(RemoteTerminalBridgeFixtures.grid)])
        guard case .replay(let drawn)? = harness.sink.calls.last else {
            Issue.record("expected a replay, got \(harness.sink.calls)")
            return
        }
        // The modes came from what it heard; no old alert is told as new.
        #expect(String(decoding: drawn, as: UTF8.self) == "tail\u{1B}[?1h\u{1B}[?2004h")
        second.events(.frame(.output(Data("\u{07}".utf8))))
        #expect(harness.sink.calls.last == .receive(Data("\u{07}".utf8)))
        #expect(harness.bridge.takeAlerts().isEmpty)
        #expect(harness.states.buffered.map(\.connection) == [.live(.observer), .connecting, .live(.controller)])
    }

    @Test func aLateFrameOfTheListeningStreamIsIgnored() async throws {
        let harness = Harness([Self.elsewhere])
        let first = try await harness.listening()
        harness.show()
        first.events(.frame(.output(Data("\u{07}".utf8))))
        first.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        _ = try await harness.nextOpen()
        #expect(harness.bridge.takeAlerts().isEmpty)
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func showingAnObserverAsksForControlAgain() async throws {
        let harness = Harness([Self.elsewhere])
        _ = try await harness.listening()
        harness.serve([RemoteTerminalBridgeFixtures.info()])
        harness.show()
        #expect(try await harness.nextOpen().role == .controller)
    }

    @Test func showingWhileOpeningStartsOnce() async throws {
        let harness = Harness([Self.elsewhere])
        let first = try await harness.listen()
        harness.serve([RemoteTerminalBridgeFixtures.info()])
        harness.show()
        let second = try await harness.nextOpen()
        #expect(second.role == .controller)
        #expect(first.handle.closed.buffered == [true])
        first.replay("x")
        #expect(harness.connection == .connecting)
        #expect(harness.outcomes.buffered.isEmpty)
        second.replay("x")
        #expect(harness.sink.calls == [.discard, .replay(Data("x".utf8))])
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    /// Shown after the server was asked and before the stream was opened.
    @Test func anAttachThatWasReplacedOpensNothing() async throws {
        let harness = Harness([Self.elsewhere])
        harness.channel.duringWait(2) { [unowned harness] in
            harness.serve([RemoteTerminalBridgeFixtures.info()])
            harness.show()
        }
        let open = try await harness.listen()
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
        open.replay("x")
        #expect(harness.connection == .live(.controller))
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func aShownTabDoesNotStartToListen() async throws {
        let harness = Harness()
        harness.show()
        harness.bridge.start()
        harness.bridge.listen { [outcomes = harness.outcomes] in outcomes.put($0) }
        #expect(await harness.outcomes.next() == .over)
        try await harness.nextOpen().events(.frame(.replayEnd))
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    /// Take Control named the Tab from the CLI before it was shown.
    @Test func aRoleTheUserChoseStaysAtTheShowing() async throws {
        let agent = Base.slotInfo("t1", labels: ["batty.agent": "claude", "batty.name": "ios-build"])
        let harness = Harness([agent])
        _ = try await harness.listening()
        harness.bridge.takeControl()
        let taken = try await harness.nextOpen()
        #expect(taken.role == .controller)
        taken.replay("")
        #expect(harness.sink.calls.isEmpty)
        harness.show()
        // Its history only: the stream it took control on goes on.
        #expect(try await harness.nextOpen().role == .observer)
        #expect(taken.handle.closed.buffered.isEmpty)
        #expect(harness.connection == .live(.controller))
    }

    @Test func aDetachedTabStaysDetachedAtTheShowing() async throws {
        let harness = Harness()
        let open = try await harness.listening()
        open.events(.ended(Base.detached, terminal: nil))
        #expect(harness.connection == .stopped(.released))
        harness.show()
        #expect(harness.connection == .stopped(.released))
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func someoneElseCanTakeControl() async throws {
        let harness = Harness()
        let open = try await harness.listening()
        harness.serve([Self.elsewhere])
        open.events(.frame(.role(.observer)))
        #expect(harness.connection == .live(.observer))
        #expect(harness.bridge.persistedRecord?.role == .observer)
        harness.show()
        #expect(try await harness.nextOpen().role == .observer)
    }

    // MARK: - Closing

    @Test func closingAListeningTabDetachesAndForgetsNothing() async throws {
        let harness = Harness()
        let open = try await harness.listening()
        harness.bridge.close()
        #expect(open.handle.closed.buffered == [true])
        #expect(harness.bridge.closeForget == nil)
        open.events(.frame(.output(Data("\u{07}".utf8))))
        #expect(harness.announced.buffered.isEmpty)
    }

    @Test func quittingDetaches() async throws {
        let harness = Harness()
        let open = try await harness.listening()
        harness.bridge.detach()
        #expect(open.handle.closed.buffered == [true])
        #expect(open.handle.sent.buffered.isEmpty)
        #expect(!harness.channel.calls.buffered.contains { if case .forget = $0 { true } else { false } })
    }

    // MARK: - With the line

    @Test func theLineStartsATabAndLosesItWhenShown() async throws {
        let controls = RemoteControlRegistry()
        let harness = Harness(controls: controls)
        harness.bridge.start()
        #expect(controls.listens.waitingForTesting(pin: RemoteTerminalBridgeFixtures.server.pin) == [harness.bridge.tabID])
        #expect(harness.channel.calls.buffered.isEmpty)
        controls.listens.open(pins: [RemoteTerminalBridgeFixtures.server.pin])
        try await harness.nextOpen().replay("$ ")
        #expect(harness.connection == .live(.controller))

        let shown = Harness(controls: controls)
        controls.listens.close()
        shown.bridge.start()
        shown.show()
        #expect(controls.listens.waitingForTesting(pin: RemoteTerminalBridgeFixtures.server.pin).isEmpty)
        let closed = Harness(controls: controls)
        closed.bridge.start()
        closed.bridge.close()
        #expect(controls.listens.waitingForTesting(pin: RemoteTerminalBridgeFixtures.server.pin).isEmpty)
    }
}
