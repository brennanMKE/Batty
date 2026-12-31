// RemoteRunMemberTabTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A Tab on a terminal of a Project that runs on a server.
nonisolated struct RemoteRunMemberTabTests {
    typealias Base = RemoteTerminalBridgeTests
    typealias Info = RunMemberControlFixtures

    static let all = ["controlOwn", "controlOthers"]
    static let otherMacs = TerminalCreator.device(name: "MacBook Pro", keyHash: Info.otherKey)

    /// The server can be reached, and the stream ends all the same.
    static let dropped = GatewayStreamEnded.Reason.failed(.transport(domain: GatewayCallError.belfryStreamDomain, code: 1011, message: ""))

    final class Harness: @unchecked Sendable {
        let channel = FakeRemoteChannel()
        let sink = RecordingRemoteSink()
        let clock = TestClock()
        let states = AsyncMailbox<RemoteTerminalSnapshot>()
        let outcomes = AsyncMailbox<RemoteListenOutcome>()
        let reports = AsyncMailbox<MissedAlertReport>()
        let bridge: RemoteTerminalBridge

        /// `restored` is the role a Tab was saved with, for one that comes back from the layout.
        init(_ info: TerminalInfo? = Info.info(), permissions: [String] = all, offered: Bool = true, controls: RemoteControlRegistry? = nil, network: RemoteNetworkCoordinator? = nil,
             restored: TerminalRole? = nil, alertsReportedTo: UInt64? = nil) {
            let (states, reports) = (states, reports)
            bridge = RemoteTerminalBridge(
                tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: .runMember(terminalID: "t1"), channel: channel, clock: clock, controls: controls,
                network: network, clientName: BelfryTerminalTags.clientName(for: .prod), alertsReportedTo: alertsReportedTo, restoredRole: restored,
                onStateChange: { states.put($0) }, onMissedAlerts: { reports.put($0) })
            bridge.setSink(sink)
            serve(info, permissions: permissions, offered: offered)
        }

        func serve(_ info: TerminalInfo?, permissions: [String] = all, offered: Bool = true) {
            let serving = RemoteTerminalBridgeFixtures.serving(info.map { [$0] } ?? [], capabilities: offered ? RemoteTerminalBridgeFixtures.offered : [])
            channel.reply { call in
                if case .device = call { return .success(.device(Info.device(permissions))) }
                return serving(call)
            }
        }

        func nextOpen() async throws -> FakeRemoteChannel.Open {
            let open = try #require(await channel.opens.next())
            await bridge.pendingAttach?.value
            return open
        }

        func start() async throws -> FakeRemoteChannel.Open {
            bridge.start()
            bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
            return try await nextOpen()
        }

        /// Live, in the role that the first attach chose.
        func live() async throws -> FakeRemoteChannel.Open {
            let open = try await start()
            open.replay("$ ")
            await bridge.pendingControlLookup?.value
            return open
        }

        func listen() async throws -> FakeRemoteChannel.Open {
            bridge.start()
            let outcomes = outcomes
            bridge.listen { outcomes.put($0) }
            return try await nextOpen()
        }

        /// Lets the next try run, `seconds` from now.
        func pass(_ seconds: Int) async throws {
            try #require(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: .seconds(seconds)) == 1)
        }

        func reopened(_ open: FakeRemoteChannel.Open) async throws -> FakeRemoteChannel.Open {
            open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
            try await pass(1)
            return try await nextOpen()
        }

        var connection: RemoteConnectionState { bridge.snapshot.connection }
        var offer: RemoteTabControl.Action? {
            let snapshot = bridge.snapshot
            return RemoteTabControl.available(connection: snapshot.connection, observedSlot: snapshot.observedSlot, control: snapshot.control,
                                              gateOpen: true, canControlOnServer: true)
        }
        func sent(_ matches: (GatewayCall) -> Bool) -> Bool { channel.calls.buffered.contains(where: matches) }
    }

    // MARK: - The first attach

    @Test func aFreeOneIsControlled() async throws {
        for creator in [Self.otherMacs, .device(name: "This Mac", keyHash: Info.myKey), .local(client: "belfry")] {
            let harness = Harness(Info.info(creator: creator, client: "batty-beta"))
            let open = try await harness.live()
            #expect(open.terminalID == "t1")
            #expect(open.role == .controller)
            #expect(open.ifUncontrolled)
            #expect(harness.connection == .live(.controller))
            #expect(harness.bridge.persistedRecord?.role == .controller)
        }
    }

    /// Measured for a Project with 20 Tabs: what each Tab asks before its stream and once it is
    /// live, shown or not. The open's own questions are in `RemoteProjectRunOpenTests`.
    /// A terminal that started within the last minute is listed once more, for a startup command
    /// that wasn't typed. The Tabs of a Project share these lists (`RemoteAnswerShare`).
    @Test(arguments: [(3_600, 20), (3, 40)])
    func whatTheTabsOfTwentyTerminalsAsk(age: Int, lists: Int) async throws {
        var asked: [String: Int] = [:], streams = 0
        for n in 0..<20 {
            let harness = Harness()
            harness.clock.setWallClock(Info.info().createdAt.addingTimeInterval(TimeInterval(age)))
            if n == 0 {
                _ = try await harness.live()
            } else {
                try await harness.listen().replay("$ ")
                #expect(await harness.outcomes.next() == .live(.controller))
            }
            await harness.bridge.pendingControlLookup?.value
            for call in harness.channel.calls.buffered { asked[call.kind, default: 0] += 1 }
            streams += 1
            #expect(harness.channel.opens.buffered.isEmpty)
        }
        #expect(asked == ["device": 20, "terminals": lists, "info": 20] && streams == 20)
    }

    @Test(arguments: [Info.otherKey, Info.myKey])
    func oneAnotherMacHoldsIsWatched(key: String) async throws {
        let harness = Harness(Info.info(holder: key))
        let open = try await harness.live()
        #expect(open.role == .observer)
        #expect(harness.offer == .takeControl)
        // A later launch may not take it either.
        #expect(harness.bridge.persistedRecord?.role == .observer)
        harness.bridge.takeControl()
        #expect(try await harness.nextOpen().role == .controller)
    }

    @Test func withoutIfUncontrolledItWatches() async throws {
        let harness = Harness(offered: false)
        #expect(try await harness.live().role == .observer)
        #expect(harness.offer == .takeControl)
    }

    /// Somebody takes control between the list and the attach.
    @Test func aFirstAttachRefusedAsControlledWatches() async throws {
        let harness = Harness()
        try await harness.start().events(.ended(.controlled, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        second.replay("$ ")
        #expect(harness.bridge.persistedRecord?.role == .observer)
        #expect(try await harness.reopened(second).role == .observer)
    }

    @Test func heldByAnotherTabHereItWatches() async throws {
        let controls = RemoteControlRegistry()
        let tabHere = FakeControlHolder(Base.claim("t1"))
        controls.register(tabHere)
        #expect(try await Harness(controls: controls).start().role == .observer)
        #expect(tabHere.yieldCount == 0)
        withExtendedLifetime(tabHere) {}
    }

    @Test func aTabThatNeverHadControlIsSavedAsAnObserver() {
        #expect(Harness().bridge.persistedRecord?.role == .observer)
    }

    // MARK: - A startup command that the server left untyped

    static let skipped = InputNotTyped(reason: InputNotTyped.Reason.tab, bytes: 12)
    static let sentence = "The startup command didn't run: the shell on gordon could have changed it. You can type it yourself."

    /// From the stream, some seconds after the start, and from the list for a Tab that wasn't attached then.
    @MainActor @Test(arguments: [false, true])
    func aCommandThatWasNotTypedIsSaid(isListed: Bool) async throws {
        var info = Info.info()
        if isListed { info.inputNotTyped = Self.skipped }
        let harness = Harness(info), model = RemoteTabModel(server: RemoteTerminalBridgeFixtures.server, terminalID: "t1", clock: harness.clock)
        let open = try await harness.live()
        if !isListed {
            model.apply(harness.bridge.snapshot)
            #expect(model.stripText == nil && model.stripDetail == nil)
            open.events(.frame(.metadata(TerminalMetadata(inputNotTyped: Self.skipped))))
            // The next frame has other news.
            open.events(.frame(.metadata(TerminalMetadata(title: "sh"))))
        }
        model.apply(harness.bridge.snapshot)
        #expect(model.stripText == Self.sentence)
        #expect(model.stripDetail == "It has a tab character, which this shell takes as the Tab key. Use spaces instead.")
        #expect(model.statusSubtitle == "\(Self.sentence) \(model.stripDetail ?? "")")
        #expect(!model.stripShowsAll && !model.dimsScreen && model.visibleNotice == nil)
        // The user typed: said once, also after a reconnect whose list still has it.
        model.noteUserInput { false }
        #expect(model.stripText == nil && model.stripDetail == nil && model.statusSubtitle == nil)
        info.inputNotTyped = Self.skipped
        harness.serve(info)
        try await harness.reopened(open).replay("$ ", start: 2)
        model.apply(harness.bridge.snapshot)
        #expect(model.connection == .live(.controller) && model.stripText == nil)
    }

    /// The Tab isn't on screen when the server gives up on the command.
    @MainActor @Test func aTabThatListensHearsItToo() async throws {
        let harness = Harness(), model = RemoteTabModel(server: RemoteTerminalBridgeFixtures.server, terminalID: "t1", clock: harness.clock)
        let open = try await harness.listen()
        open.replay("$ ")
        #expect(await harness.outcomes.next() == .live(.controller))
        open.events(.frame(.metadata(TerminalMetadata(inputNotTyped: Self.skipped))))
        model.apply(harness.bridge.snapshot)
        #expect(model.stripText == Self.sentence)
    }

    /// Another Mac, or a later launch: somebody typed there since, so it is no news. Input in the
    /// first seconds came from before the server gave up, or from the terminal itself.
    @Test(arguments: [(1, true), (10, false)])
    func aCommandThatSomebodyHasSeenToIsNotSaid(typedAfter seconds: Int, isSaid: Bool) async throws {
        var info = Info.info()
        info.inputNotTyped = Self.skipped
        info.lastInputAt = info.createdAt.addingTimeInterval(TimeInterval(seconds))
        let harness = Harness(info)
        _ = try await harness.live()
        #expect(harness.bridge.snapshot.metadata?.inputNotTyped == (isSaid ? Self.skipped : nil))
    }

    /// The server tells only the streams that are attached when it gives up.
    @MainActor @Test(arguments: [false, true])
    func aCommandGivenUpOnBetweenTheListAndTheAttachIsSaid(listens: Bool) async throws {
        let harness = Harness(), model = RemoteTabModel(server: RemoteTerminalBridgeFixtures.server, terminalID: "t1", clock: harness.clock)
        let open = if listens { try await harness.listen() } else { try await harness.start() }
        var info = Info.info()
        info.inputNotTyped = Self.skipped
        harness.serve(info)
        open.replay("$ ")
        await harness.bridge.pendingControlLookup?.value
        model.apply(harness.bridge.snapshot)
        #expect(model.connection == .live(.controller) && model.stripText == Self.sentence)
    }

    /// Only a running Project's Tab, so nothing changes in Batty, where there are none.
    @Test func anOrdinaryTabSaysNothingOfIt() async throws {
        let channel = FakeRemoteChannel()
        let bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: .attach(terminalID: "t1", role: .controller), channel: channel, clock: TestClock())
        bridge.setSink(RecordingRemoteSink())
        bridge.start()
        bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        let open = try #require(await channel.opens.next())
        open.replay("$ ")
        open.events(.frame(.metadata(TerminalMetadata(title: "sh", inputNotTyped: Self.skipped))))
        #expect(bridge.snapshot.metadata?.title == "sh" && bridge.snapshot.metadata?.inputNotTyped == nil)
    }

    @MainActor @Test func theSentenceStaysThroughAQuickReconnect() async throws {
        let clock = TestClock(), model = RemoteTabModel(server: RemoteTerminalBridgeFixtures.server, terminalID: "t1", clock: clock)
        func snapshot(_ connection: RemoteConnectionState) -> RemoteTerminalSnapshot {
            RemoteTerminalSnapshot(terminalID: "t1", connection: connection, metadata: TerminalMetadata(inputNotTyped: Self.skipped))
        }
        model.apply(snapshot(.live(.controller)))
        #expect(model.stripText == Self.sentence)
        model.apply(snapshot(.reconnecting(attempt: 1)))
        #expect(model.stripText == Self.sentence && !model.dimsScreen)
        model.updateServerName("rimu")
        #expect(model.stripText == Self.sentence.replacingOccurrences(of: "gordon", with: "rimu"))
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: RemoteTabModel.stripDelay) == 1)
        await model.stripTask?.value
        #expect(model.stripText == "Reconnecting to rimu\u{2026}" && model.dimsScreen && model.stripDetail == nil)
        // A sentence about the reconnect goes first, for its ten seconds.
        var live = snapshot(.live(.observer))
        live.missedOutput = RemoteMissedOutput(sequence: 1, droppedBytes: 1)
        model.apply(live)
        #expect(model.stripText == RemoteTabStatusText.missedOutput && model.stripDetail == nil)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: RemoteTabModel.reconnectNoticeDuration) == 1)
        await model.stripTask?.value
        #expect(model.stripText == RemoteTabStatusText.commandNotRun(server: "rimu"))
    }

    /// The texts name the reason and never what the server sent.
    @Test func everyReasonHasAText() {
        let reasons = [InputNotTyped.Reason.tab, InputNotTyped.Reason.tooLong, InputNotTyped.Reason.controlCharacter, "make TOKEN=secret"]
        let texts = reasons.map { RemoteTabStatusText.commandNotRunDetail(InputNotTyped(reason: $0, bytes: 1)) }
        #expect(Set(texts).count == 4 && texts.allSatisfy { !$0.contains("secret") })
    }

    // MARK: - Nothing starts

    @Test func aRunMemberNeverCreates() async throws {
        let harness = Harness()
        let second = try await harness.reopened(try await harness.live())
        second.replay("$ ", start: 2)
        harness.serve(nil)
        second.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        try await harness.pass(1)
        #expect(await harness.states.next { $0.connection == .stopped(.gone) } != nil)
        harness.bridge.retryNow()
        harness.bridge.networkAvailable(trigger: .network)
        harness.bridge.close()
        #expect(!harness.sent(RemoteRunMemberTabFixtures.isWrite))
    }

    @Test func aGoneOneStartsNothing() async throws {
        let harness = Harness(nil)
        harness.bridge.start()
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(await harness.states.next { $0.connection == .stopped(.gone) } != nil)
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(!harness.sent(RemoteRunMemberTabFixtures.isWrite))
    }

    @Test func anEndedOneShowsItsExitCodeAndOutput() async throws {
        var info = Info.info()
        info.state = .exited(code: 1)
        let harness = Harness()
        harness.channel.reply { call in
            switch call {
            case .device: .success(.device(Info.device()))
            case .terminals: .success(.terminals([info]))
            case .rawOutput: .success(.rawOutput(GatewayRawOutput(bytes: Data("failed\r\n".utf8), truncated: false)))
            case .terminalStatuses: .success(RemoteTerminalEndedOutputTests.status(end: 8))
            default: .success(.done)
            }
        }
        harness.bridge.start()
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(await harness.states.next { $0.connection == .ended(exitCode: 1) } != nil)
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.discard, .replay(Data("failed\r\n".utf8))])
        #expect(harness.bridge.snapshot.endedOutput == .complete)
        // This Tab never controlled it, so the server keeps its record.
        harness.bridge.close()
        #expect(harness.bridge.closeForget == nil)
        #expect(!harness.sent(RemoteRunMemberTabFixtures.isWrite))
    }

    @Test(arguments: [true, false])
    func closingATabWhoseProgramEndedForgetsOnlyThisAppsOwn(isOwn: Bool) async throws {
        let harness = Harness(Info.info(creator: isOwn ? .device(name: "This Mac", keyHash: Info.myKey) : Self.otherMacs))
        try await harness.live().events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        harness.bridge.close()
        #expect((harness.bridge.closeForget != nil) == isOwn)
    }

    @Test func startMyOwnIsNotOffered() async throws {
        let labels = [ProjectSlotRequest.projectLabel: UUID().uuidString.lowercased(), ProjectSlotRequest.slotLabel: "0.0"]
        let harness = Harness(Info.info(creator: Self.otherMacs, holder: Info.otherKey, labels: labels))
        _ = try await harness.live()
        #expect(harness.bridge.snapshot.observedSlot == nil)
        #expect(harness.offer == .takeControl)
        harness.bridge.startOwn(Base.slot, onCreated: { _ in })
        #expect(!harness.sent(RemoteRunMemberTabFixtures.isWrite))
    }

    // MARK: - Drops

    @Test func aShortDropKeepsControlOfAnotherMacsTerminal() async throws {
        // The server may still count the old stream.
        for holder in [nil, Info.myKey] {
            let harness = Harness(Info.info(creator: Self.otherMacs))
            let open = try await harness.live()
            harness.serve(Info.info(creator: Self.otherMacs, holder: holder))
            let second = try await harness.reopened(open)
            #expect(second.role == .controller)
            #expect(second.ifUncontrolled)
        }
    }

    @Test func controlTakenDuringADropIsNotTakenBack() async throws {
        let harness = Harness()
        let open = try await harness.live()
        harness.serve(Info.info(holder: Info.otherKey))
        let second = try await harness.reopened(open)
        #expect(second.role == .observer)
        second.replay("$ ", start: 2)
        // Free again, and still only the user takes it.
        harness.serve(Info.info())
        #expect(try await harness.reopened(second).role == .observer)
    }

    /// The other app took control while this Tab was connected.
    @Test func whatAnotherAppOfThisMacTookStaysThere() async throws {
        let harness = Harness()
        let open = try await harness.live()
        harness.serve(Info.info(holder: Info.myKey))
        open.events(.frame(.role(.observer)))
        #expect(try await harness.reopened(open).role == .observer)
    }

    @Test(arguments: [GatewayStreamEnded.Reason.failed(.transport(domain: GatewayCallError.belfryStreamDomain, code: 4004, message: "displaced"))])
    func aTabThatWasReplacedDoesNotTakeControlFromAnotherApp(reason: GatewayStreamEnded.Reason) async throws {
        let harness = Harness()
        let open = try await harness.live()
        harness.serve(Info.info(holder: Info.myKey))
        open.events(.ended(reason, terminal: nil))
        #expect(harness.connection == .stopped(.displaced))
        harness.bridge.retryNow()
        #expect(try await harness.nextOpen().role == .observer)
    }

    // MARK: - Streams with names (#1306)

    @Test func itsOwnNamedStreamIsTakenBackAtOnce() async throws {
        let harness = Harness(Info.info(creator: Self.otherMacs))
        let open = try await harness.live()
        harness.serve(Info.info(creator: Self.otherMacs, holder: Info.myKey, stream: Info.ownStream))
        let second = try await harness.reopened(open)
        #expect(second.role == .controller && second.ifUncontrolled)
    }

    /// The first try after an hour, where the old rules wait and ask again.
    @Test func alsoAnHourLater() async throws {
        let harness = Harness()
        try await harness.awayForLong(findsStream: Info.ownStream, after: 3600)
        let second = try await harness.nextOpen()
        #expect(second.role == .controller && second.ifUncontrolled)
        second.replay("$ ", start: 2)
        #expect(harness.connection == .live(.controller))
    }

    /// Of a Tab closed here a moment ago, or from before a crash.
    @Test func aNewTabTakesThisAppsOwnLostStream() async throws {
        let open = try await Harness(Info.info(holder: Info.myKey, stream: Info.ownStream)).start()
        #expect(open.role == .controller && open.ifUncontrolled)
    }

    /// `belfry control` took it a second ago, or an hour ago: watched at once in either case.
    @Test func anotherProgramOfThisMacIsNotRobbed() async throws {
        let short = Harness()
        let open = try await short.live()
        short.serve(Info.info(holder: Info.myKey, stream: Info.otherStream))
        let second = try await short.reopened(open)
        #expect(second.role == .observer)
        second.replay("$ ", start: 2)
        await short.bridge.pendingControlLookup?.value
        #expect(short.offer == .takeControl)
        #expect(RemoteTabStatusText.statusLine(short.connection, server: "gordon", control: short.bridge.snapshot.control)
            == "Observing · another program on this Mac in control")
        // It lets go, and still only the user takes it.
        short.serve(Info.info())
        second.events(.frame(.control(.uncontrolled)))
        await short.bridge.pendingAttach?.value
        #expect(short.channel.opens.buffered.isEmpty)
        #expect(try await short.reopened(second).role == .observer)

        let long = Harness()
        try await long.awayForLong(findsStream: Info.otherStream, after: 3600)
        #expect(try await long.nextOpen().role == .observer)
    }

    /// Also after the user chose the role: the late stream isn't theirs.
    @Test func aLateAttachOfThisTabLeavesItInControl() async throws {
        let harness = Harness(Info.info(holder: Info.otherKey))
        try await harness.live().events(.frame(.control(.uncontrolled)))
        harness.bridge.takeControl()
        let open = try await harness.nextOpen()
        open.replay("$ ", start: 2)
        harness.serve(Info.info())
        open.events(.frame(.role(.observer)))
        open.events(.frame(.control(TerminalControl(controller: "This Mac", controlledBy: .device(name: "This Mac", keyHash: Info.myKey), controllerStream: Info.ownStream))))
        open.events(.frame(.control(.uncontrolled)))
        let second = try await harness.nextOpen()
        #expect(second.role == .controller && second.ifUncontrolled)
    }

    /// Another Mac with this app and this terminal has the same name, and another key.
    @Test func anotherMacsStreamIsNeverOwn() async throws {
        let harness = Harness()
        let open = try await harness.live()
        harness.serve(Info.info(holder: Info.otherKey, stream: Info.ownStream))
        #expect(try await harness.reopened(open).role == .observer)
    }

    @Test func aTabHereThatHasControlKeepsIt() async throws {
        let controls = RemoteControlRegistry()
        let tabHere = FakeControlHolder(Base.claim("t1"))
        controls.register(tabHere)
        let harness = Harness(Info.info(holder: Info.myKey, stream: Info.ownStream), controls: controls)
        #expect(try await harness.live().role == .observer)
        #expect(tabHere.yieldCount == 0)
        withExtendedLifetime(tabHere) {}
    }

    /// `belfry control` attached between the list and the attach, so the server refuses with 4002.
    @Test func aRefusedAttachWatches() async throws {
        let harness = Harness()
        let open = try await harness.live()
        harness.serve(Info.info(holder: Info.myKey, stream: Info.ownStream))
        try await harness.reopened(open).events(.ended(.controlled, terminal: nil))
        let third = try await harness.nextOpen()
        #expect(third.role == .observer)
        third.replay("$ ", start: 2)
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    // MARK: - Streams without names

    /// Longer than the server counts a lost stream. First it isn't clear whose
    /// the control is; then the server has had time to drop an old stream.
    @Test func afterALongAbsenceAnotherAppOfThisMacKeepsControl() async throws {
        let harness = Harness()
        try await harness.awayForLong()
        for wait in [1, 2, 4, 8, 16, 30] {
            #expect(harness.channel.opens.buffered.isEmpty)
            try await harness.pass(wait)
        }
        #expect(try await harness.nextOpen().role == .observer)
    }

    @Test func aServerThatSleptGivesControlBackOnceItDropsTheOldStream() async throws {
        let harness = Harness()
        try await harness.awayForLong()
        try await harness.pass(1)
        try #require(await harness.clock.waitForSleepers(1))
        harness.serve(Info.info())
        try await harness.pass(2)
        #expect(try await harness.nextOpen().role == .controller)
    }

    /// The server is there, but no stream gets through. The old one is long
    /// gone, so control by this Mac's key is another app's.
    @Test func triesThatFailDoNotMakeTheTimeForTheOldStreamLonger() async throws {
        let harness = Harness()
        var open = try await harness.live()
        for wait in [1, 2, 4, 8, 16] {
            open.events(.ended(Self.dropped, terminal: nil))
            try await harness.pass(wait)
            open = try await harness.nextOpen()
            #expect(open.role == .controller)
        }
        harness.serve(Info.info(holder: Info.myKey))
        open.events(.ended(Self.dropped, terminal: nil))
        try await harness.pass(30)
        try #require(await harness.clock.waitForSleepers(1))
        #expect(harness.channel.opens.buffered.isEmpty)
        harness.bridge.close()
    }

    /// It ends between the list and the attach.
    @Test func oneThatEndsBeforeTheServerAttachesItIsNotForgotten() async throws {
        var ended = Info.info()
        ended.state = .exited(code: 0)
        let harness = Harness()
        let open = try await harness.start()
        #expect(harness.bridge.persistedRecord?.role == .observer)
        harness.channel.reply { call in
            switch call {
            case .rawOutput: .success(.rawOutput(GatewayRawOutput(bytes: Data("bye".utf8), truncated: false)))
            case .terminalStatuses: .success(RemoteTerminalEndedOutputTests.status(end: 3))
            default: .success(.done)
            }
        }
        open.events(.ended(Self.dropped, terminal: ended))
        #expect(harness.connection == .ended(exitCode: 0))
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.bridge.snapshot.endedOutput == .complete)
        harness.bridge.close()
        #expect(harness.bridge.closeForget == nil)
    }

    // MARK: - The lost stream of a Tab closed before

    @Test func itGetsControlOnceTheServerDropsAStreamLostBefore() async throws {
        let harness = Harness(Info.info(holder: Info.myKey))
        let open = try await harness.live()
        #expect(open.role == .observer)
        harness.serve(Info.info())
        open.events(.frame(.control(.uncontrolled)))
        let second = try await harness.nextOpen()
        #expect(second.role == .controller)
        #expect(second.ifUncontrolled)
        second.replay("$ ", start: 2)
        #expect(harness.connection == .live(.controller))
    }

    enum Freed: CaseIterable { case byAnotherMac, muchLater, afterItWasTaken, takenAgain, takenAndFreed, withoutAnAnswer }

    @Test(arguments: Freed.allCases)
    func otherwiseOnlyTheUserTakesWhatIsFreed(_ freed: Freed) async throws {
        let harness = Harness(Info.info(holder: freed == .byAnotherMac ? Info.otherKey : freed == .afterItWasTaken ? nil : Info.myKey))
        let open = try await harness.live()
        harness.serve(freed == .takenAgain ? Info.info(holder: Info.otherKey) : Info.info())
        switch freed {
        case .byAnotherMac, .takenAgain: break
        case .takenAndFreed: open.events(.frame(.control(TerminalControl(controller: "MacBook Pro", controlledBy: Self.otherMacs))))
        case .muchLater: await harness.clock.advance(by: .seconds(60))
        case .afterItWasTaken: open.events(.frame(.role(.observer)))
        case .withoutAnAnswer: harness.channel.reply { _ in .failure(RemoteTerminalEndedOutputTests.lost) }
        }
        open.events(.frame(.control(.uncontrolled)))
        await harness.bridge.pendingAttach?.value
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.connection == .live(.observer))
        #expect(open.handle.closed.buffered.isEmpty)
    }

    @Test func permissionsAreReadAgainAtEachAttach() async throws {
        let harness = Harness(Info.info(creator: Self.otherMacs), permissions: ["controlOwn", "observeOthers"])
        let first = try await harness.live()
        #expect(first.role == .observer)
        #expect(harness.offer == nil)
        harness.serve(Info.info(creator: Self.otherMacs))
        let second = try await harness.reopened(first)
        second.replay("$ ", start: 2)
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.offer == .takeControl)
        harness.bridge.takeControl()
        let third = try await harness.nextOpen()
        third.replay("$ ", start: 2)
        #expect(harness.connection == .live(.controller))
        harness.serve(Info.info(creator: Self.otherMacs), permissions: ["controlOwn", "observeOthers"])
        #expect(try await harness.reopened(third).role == .observer)
    }

    /// One question of a try gets no answer. That says nothing about control.
    @Test(arguments: ["device", "terminals", "info"])
    func aQuestionWithoutAnAnswerIsAskedAgain(unanswered: String) async throws {
        let harness = Harness()
        let open = try await harness.live()
        let serving = RemoteTerminalBridgeFixtures.serving([Info.info()], capabilities: RemoteTerminalBridgeFixtures.offered)
        harness.channel.reply { call in
            let name = switch call {
            case .device: "device"
            case .terminals: "terminals"
            default: "info"
            }
            if name == unanswered { return .failure(RemoteTerminalEndedOutputTests.lost) }
            return name == "device" ? .success(.device(Info.device())) : serving(call)
        }
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        try await harness.pass(1)
        try #require(await harness.clock.waitForSleepers(1))
        harness.serve(Info.info())
        try await harness.pass(2)
        #expect(try await harness.nextOpen().role == .controller)
    }

    // MARK: - As every remote Tab

    @Test func aSilentServerIsSaidAndTypingGoesOn() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.silence(true))
        #expect(harness.bridge.snapshot.isSilent)
        #expect(harness.connection == .live(.controller))
        open.events(.silence(false))
        #expect(!harness.bridge.snapshot.isSilent)
    }

    @Test func aParkedTabComesBackWhenTheServerAnswers() async throws {
        let harness = Harness()
        let open = try await harness.live()
        harness.bridge.networkUnavailable()
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.connection == .unreachable)
        harness.channel.reply { _ in .failure(RemoteTerminalEndedOutputTests.lost) }
        harness.bridge.networkAvailable(trigger: .network)
        await harness.bridge.pendingAttach?.value
        #expect(harness.bridge.waitsForServer)
        harness.serve(Info.info())
        #expect(harness.bridge.serverAnswered {})
        let second = try await harness.nextOpen()
        #expect(second.role == .controller)
        second.replay("$ ", start: 2)
        #expect(harness.connection == .live(.controller))
    }

    // MARK: - Before it is shown

    @Test func anUnshownOneListensForBells() async throws {
        let harness = Harness()
        let open = try await harness.listen()
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
        open.replay("$ ")
        #expect(await harness.outcomes.next() == .live(.controller))
        open.events(.frame(.output(Data("\u{07}".utf8))))
        #expect(harness.bridge.takeAlerts() == [.bell])
        #expect(harness.sink.calls.isEmpty)
        #expect(open.handle.sent.buffered.isEmpty)
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        let history = try await harness.nextOpen()
        #expect(history.role == .observer)
        history.replay("$ \u{07}")
        #expect(harness.connection == .live(.controller))
        #expect(open.handle.closed.buffered.isEmpty)
    }

    @Test func itWaitsInTheLineOfTabsThatListen() async throws {
        let controls = RemoteControlRegistry()
        controls.listens.open(pins: [RemoteTerminalBridgeFixtures.server.pin])
        let harness = Harness(controls: controls)
        harness.bridge.start()
        let open = try await harness.nextOpen()
        open.replay("$ ")
        #expect(harness.connection == .live(.controller))
        harness.bridge.close()
    }

    /// The server may still count the stream it listened on.
    @Test func shownWhileItBeginsToListenItGetsControl() async throws {
        let harness = Harness()
        _ = try await harness.listen()
        harness.serve(Info.info(holder: Info.myKey))
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(try await harness.nextOpen().role == .controller)
    }

    @Test(arguments: [true, false])
    func atItsFirstShowingAWatchingTabAsksAgain(isFree: Bool) async throws {
        let harness = Harness(Info.info(holder: Info.otherKey))
        let open = try await harness.listen()
        #expect(open.role == .observer)
        open.replay("$ ")
        #expect(harness.bridge.persistedRecord?.role == .observer)
        if isFree { harness.serve(Info.info()) }
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(try await harness.nextOpen().role == (isFree ? .controller : .observer))
    }

    @Test func demotedWhileListeningItWatchesWhenShown() async throws {
        let harness = Harness()
        let open = try await harness.listen()
        open.replay("$ ")
        open.events(.frame(.role(.observer)))
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(try await harness.nextOpen().role == .observer)
    }

    /// The first try to listen found it in use; the second got control.
    @Test func anEarlierTryToListenDoesNotUndoADemotion() async throws {
        let harness = Harness(Info.info(holder: Info.otherKey))
        let first = try await harness.listen()
        #expect(first.role == .observer)
        first.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.outcomes.next() == .unreachable)
        harness.serve(Info.info())
        let second = try await harness.listen()
        #expect(second.role == .controller)
        second.replay("$ ")
        second.events(.frame(.role(.observer)))
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(try await harness.nextOpen().role == .observer)
    }

    // MARK: - The Tab

    @MainActor @Test func theTabKnowsItsTerminalBeforeItAttaches() {
        let tab = TabRuntime(remote: RemoteTabSpec(server: RemoteTerminalBridgeFixtures.server, request: .runMember(terminalID: "t1"), channel: FakeRemoteChannel(), clock: TestClock()))
        #expect(tab.remote?.terminalID == "t1")
        #expect(tab.runSlot == nil)
        tab.remoteBridge?.close()
    }
}

private extension RemoteRunMemberTabTests.Harness {
    /// Live as controller, then `seconds` without an answer. The server's next
    /// answer starts a try that finds that this Mac's key has control.
    func awayForLong(findsStream stream: String? = nil, after seconds: Int = 60) async throws {
        let open = try await live()
        channel.reply { _ in .failure(RemoteTerminalEndedOutputTests.lost) }
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        for wait in [1, 2, 4, 8, 16] { try await pass(wait) }
        #expect(await states.next { $0.connection == .unreachable } != nil)
        serve(RunMemberControlFixtures.info(holder: RunMemberControlFixtures.myKey, stream: stream))
        #expect(await clock.advance(by: .seconds(seconds)) == 0)
        #expect(bridge.serverAnswered {})
    }
}
