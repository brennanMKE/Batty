// RemoteRepeatedCreateTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A create without an answer is looked for, then sent again with its id, and
/// never becomes a second terminal (#1291).
nonisolated struct RemoteRepeatedCreateTests {
    typealias Harness = RemoteCreateWaitHarness
    typealias Fixtures = RemoteTerminalBridgeTests
    typealias Report = RemoteLostCreateTests.Report

    static let noAnswer = RemoteSlotCreateFixtures.noAnswer
    static let failed = RemoteConnectionState.stopped(.createFailed(noAnswer))

    /// A server that offers `terminals.createOnce`, its Tabs, and what they report.
    private struct World {
        let server: ScriptedCreateServer
        let harness: Harness
        let reports = AsyncMailbox<Report>()

        init(_ answers: [ScriptedCreateServer.Answer], createOnce: Bool = true) {
            server = ScriptedCreateServer(answers)
            harness = Harness(server)
            server.offerCreateOnce()
            if !createOnce {
                server.change { $0.capabilities = [] }
                server.inner.setStatus(ScriptedCreateServer.helper(passesCreateIDs: false))
            }
            let reports = reports
            harness.controls.reportLostCreates { _, id in reports.put(.unseen(id)) } onUnansweredCreate: { _ in reports.put(.unanswered) }
        }

        /// A Tab whose create got no answer, and that waits to go on. It knows
        /// which start of the server got the create, unless `info` is held.
        func losing(_ request: RemoteTerminalRequest = Harness.byHand, holdsInfo: Bool = false) async throws -> Harness.Tab {
            let tab = harness.tab(request)
            try #require(await tab.states.next { $0.connection != .connecting }?.connection == .reconnecting(attempt: 1))
            try #require(await tab.clock.waitForSleepers(1))
            if !holdsInfo { try await noted(tab) }
            return tab
        }

        /// The answer which start of the server gets the create is stored. A
        /// Project's Tab doesn't ask.
        func noted(_ tab: Harness.Tab) async throws {
            guard let note = tab.bridge.pendingServerNote else { return }
            try #require(await awaitBounded { await note.value })
        }

        func bodies() -> [CreateTerminalRequest] { server.creates.buffered }
    }

    private func opened(_ tab: Harness.Tab, _ world: World) async throws -> FakeRemoteChannel.Open {
        try #require(await tab.obtained() != nil)
        return try #require(await world.server.inner.opens.next())
    }

    // MARK: - New Remote Terminal

    /// The first never reached the server, so the repeat makes the terminal.
    @Test func aNewRemoteTerminalWithoutAnAnswerIsRepeatedWithTheSameID() async throws {
        let world = World([.refuse(Self.noAnswer)])
        let tab = try await world.losing()
        defer { tab.bridge.close() }
        await tab.clock.advance(by: .seconds(1))
        let open = try await opened(tab, world)
        #expect(open.terminalID == "new1" && open.role == .controller)
        let bodies = world.bodies()
        #expect(bodies.count == 2 && bodies[0] == bodies[1])
        let id = try #require(bodies.first?.requestID)
        #expect(CreateRequestID.isValid(id))
        #expect(bodies.first?.labels[RemoteSentCreate.label] == id)
        #expect(world.server.madeCount == 1)
    }

    /// The server started it: it is found, and no create is sent.
    @Test(arguments: [true, false])
    func theTabGetsTheTerminalThatTheServerStarted(createOnce: Bool) async throws {
        let world = World([.lose], createOnce: createOnce)
        let tab = try await world.losing()
        defer { tab.bridge.close() }
        await tab.clock.advance(by: .seconds(1))
        let open = try await opened(tab, world)
        #expect(open.terminalID == "new1" && open.role == .controller)
        // Another client may have taken control since.
        #expect(open.ifUncontrolled == createOnce)
        #expect(world.server.createCount == 1)
        #expect(world.reports.buffered.isEmpty)
        open.events(.frame(.replayEnd))
        #expect(tab.bridge.snapshot.connection == .live(.controller))
    }

    /// The first create begins only after the Tab has looked.
    @Test func theRepeatGetsTheFirstTerminal() async throws {
        let world = World([.late])
        let tab = try await world.losing()
        defer { tab.bridge.close() }
        world.server.holdNextLookup()
        await tab.clock.advance(by: .seconds(1))
        try #require(await world.server.lookups.next() != nil)
        world.server.finishLate()
        world.server.releaseLookup()
        #expect(try await opened(tab, world).terminalID == "new1")
        #expect(world.server.createCount == 2)
        #expect(world.server.madeCount == 1)
        #expect(world.reports.buffered == [.unanswered], "a second one would still be found")
    }

    @Test func itIsRepeatedWhenTheNetworkIsBack() async throws {
        let world = World([.hold])
        let tab = world.harness.tab(Harness.byHand)
        defer { tab.bridge.close() }
        try #require(await world.server.creates.next() != nil)
        try await world.noted(tab)
        tab.bridge.networkUnavailable()
        world.server.answerHeld(.refuse(Self.noAnswer))
        try #require(await tab.states.next { $0.connection != .connecting }?.connection == .unreachable)
        #expect(tab.clock.pendingCount == 0)
        tab.bridge.networkAvailable(trigger: .network)
        #expect(try await opened(tab, world).terminalID == "new1")
        #expect(world.server.madeCount == 1)
    }

    @Test(arguments: ["try again", "server"])
    func tryAgainAndTheServersReturnOnlyRepeat(_ why: String) async throws {
        let world = World([.refuse(Self.noAnswer)])
        let tab = try await world.losing()
        defer { tab.bridge.close() }
        if why == "server" {
            tab.bridge.networkUnavailable()
            world.server.failLookups(Self.noAnswer)
            tab.bridge.networkAvailable(trigger: .network)
            try #require(await tab.states.next { $0.connection == .unreachable } != nil)
            try #require(await tab.states.next { $0.connection == .unreachable } != nil)
            world.server.failLookups(nil)
            #expect(tab.bridge.serverAnswered {})
        } else {
            tab.bridge.retryNow()
        }
        #expect(try await opened(tab, world).terminalID == "new1")
        let bodies = world.bodies()
        #expect(bodies.count == 2 && bodies[0] == bodies[1])
    }

    /// Lost twice: still the first id, and still one terminal.
    @Test func aRepeatWithoutAnAnswerIsRepeatedToo() async throws {
        let world = World([.refuse(Self.noAnswer), .late])
        let tab = try await world.losing()
        defer { tab.bridge.close() }
        await tab.clock.advance(by: .seconds(1))
        try #require(await tab.states.next { $0.connection == .reconnecting(attempt: 2) } != nil)
        try #require(await tab.clock.waitForSleepers(1))
        world.server.finishLate()
        await tab.clock.advance(by: .seconds(2))
        #expect(try await opened(tab, world).terminalID == "new1")
        #expect(Set(world.bodies().compactMap(\.requestID)).count == 1)
        #expect(world.server.madeCount == 1)
    }

    // MARK: - When it isn't safe

    private func expectStops(_ tab: Harness.Tab, _ world: World, creates: Int = 1) async {
        #expect(await tab.stopped()?.connection == Self.failed)
        #expect(await world.reports.next() == .unanswered)
        #expect(world.server.createCount == creates)
        #expect(!RemoteTabControl.canRetry(tab.bridge.snapshot.connection, createWait: nil))
    }

    @Test func anOlderServerStopsAsBefore() async throws {
        let world = World([.refuse(Self.noAnswer)])
        world.server.change { $0.capabilities = [ServerCapability.streamIfUncontrolled] }
        let tab = try await world.losing()
        await tab.clock.advance(by: .seconds(1))
        await expectStops(tab, world)
    }

    /// Whether the older helper sent the create, or took over since.
    @Test(arguments: [true, false])
    func anOlderHelperStopsAsBefore(sentIt: Bool) async throws {
        let world = World([.refuse(Self.noAnswer)])
        if sentIt { world.server.inner.setStatus(ScriptedCreateServer.helper(passesCreateIDs: false)) }
        let tab = try await world.losing()
        world.server.inner.setStatus(ScriptedCreateServer.helper(passesCreateIDs: sentIt))
        await tab.clock.advance(by: .seconds(1))
        await expectStops(tab, world)
    }

    @Test func aServerThatRestartedMeanwhileStops() async throws {
        let world = World([.refuse(Self.noAnswer)])
        let tab = try await world.losing()
        world.server.change { $0.instanceID = "start2" }
        await tab.clock.advance(by: .seconds(1))
        await expectStops(tab, world)
    }

    /// The question sent beside the create is answered only by the next start,
    /// soon enough by the Tab's clock.
    @Test func aServerThatSaysItsStartOnlyAfterItsRestartStops() async throws {
        let world = World([.refuse(Self.noAnswer)])
        world.server.knowsInstance("start1")
        world.server.holdNextInfo()
        let tab = try await world.losing(holdsInfo: true)
        try #require(await world.server.infoHeld.next() != nil)
        world.server.change { $0.instanceID = "start2" }
        world.server.releaseInfo()
        try #require(tab.bridge.pendingServerNote != nil)
        try await world.noted(tab)
        await tab.clock.advance(by: .seconds(1))
        await expectStops(tab, world)
    }

    /// An update keeps the ids (Belfry 0229), and with them the instance.
    @Test func aServerThatWasUpdatedInPlaceIsAskedAgain() async throws {
        let world = World([.late])
        let tab = try await world.losing()
        defer { tab.bridge.close() }
        world.server.change { $0.serverVersion = "0.4.2" }
        await tab.clock.advance(by: .seconds(1))
        #expect(try await opened(tab, world).terminalID == "new1")
        #expect(world.server.createCount == 2)
    }

    /// Its answer was cut off by the update, so the new image doesn't have
    /// it, but it lists the terminal.
    @Test func aTerminalWhoseAnswerTheServerForgotIsFound() async throws {
        let world = World([.lose])
        let tab = try await world.losing()
        defer { tab.bridge.close() }
        world.server.forgetAnswers()
        await tab.clock.advance(by: .seconds(1))
        #expect(try await opened(tab, world).terminalID == "new1")
        #expect(world.server.madeCount == 1)
    }

    @Test(arguments: [480, -10])
    func afterEightMinutesOrWithTheClockSetBackItStops(_ seconds: Int) async throws {
        let world = World([.refuse(Self.noAnswer)])
        let tab = try await world.losing()
        tab.clock.setWallClock(tab.clock.now.addingTimeInterval(TimeInterval(seconds)))
        await tab.clock.advance(by: .seconds(1))
        await expectStops(tab, world)
    }

    /// Set back by less than the time that has passed since.
    @Test func aClockSetBackALittleDoesNotMakeTheLimitLonger() async throws {
        let world = World([.refuse(Self.noAnswer)])
        let tab = world.harness.tab(Harness.byHand)
        try #require(await tab.clock.waitForSleepers(1))
        tab.bridge.networkUnavailable()
        await tab.clock.advance(by: .seconds(700))
        tab.clock.setWallClock(tab.clock.now.addingTimeInterval(-600))
        tab.bridge.networkAvailable(trigger: .network)
        await expectStops(tab, world)
    }

    /// Time asleep counts, but a terminal that is there is still found.
    @Test func afterANightTheTerminalIsStillFound() async throws {
        let world = World([.lose])
        let tab = try await world.losing()
        defer { tab.bridge.close() }
        world.server.forgetAnswers()
        tab.clock.setWallClock(tab.clock.now.addingTimeInterval(30_000))
        await tab.clock.advance(by: .seconds(1))
        #expect(try await opened(tab, world).terminalID == "new1")
        #expect(world.server.createCount == 1)
    }

    /// The time runs out between the look and the create.
    @Test func aRepeatThatWouldBeTooLateIsNotSent() async throws {
        let world = World([.refuse(Self.noAnswer)])
        let tab = try await world.losing()
        world.server.holdNextLookup()
        await tab.clock.advance(by: .seconds(1))
        _ = try #require(await world.server.lookups.next())
        world.server.holdNextConnect()
        world.server.releaseLookup()
        try #require(await world.server.connectHeld.next() != nil)
        tab.clock.setWallClock(tab.clock.now.addingTimeInterval(480))
        world.server.releaseConnect()
        try #require(await tab.states.next { $0.connection == .reconnecting(attempt: 2) } != nil)
        try #require(await tab.clock.waitForSleepers(1))
        await tab.clock.advance(by: .seconds(2))
        await expectStops(tab, world)
    }

    /// Belfry allows 6 a minute; the first may have used the last one.
    @Test(arguments: [RemoteCreateWaitTests.rateLimited(10), RemoteCreateWaitTests.restarting])
    func aRepeatThatIsRefusedForNowLooksAndRepeats(_ refusal: GatewayCallError) async throws {
        let world = World([.refuse(Self.noAnswer), .refuse(refusal)])
        let tab = try await world.losing()
        defer { tab.bridge.close() }
        await tab.clock.advance(by: .seconds(1))
        let told = try #require(await tab.waiting())
        let looks = world.server.lookups.buffered.count
        try await world.harness.pass(told.seconds)
        #expect(try await opened(tab, world).terminalID == "new1")
        #expect(world.server.lookups.buffered.count > looks)
        #expect(Set(world.bodies().compactMap(\.requestID)).count == 1)
        #expect(world.server.createCount == 3)
    }

    @Test func aRefusedRepeatStopsWithTheRefusal() async throws {
        let world = World([.refuse(Self.noAnswer), .refuse(RemoteLostCreateTests.forbidden)])
        let tab = try await world.losing()
        await tab.clock.advance(by: .seconds(1))
        #expect(await tab.stopped()?.connection == .stopped(.createFailed(RemoteLostCreateTests.forbidden)))
        #expect(world.server.createCount == 2)
    }

    /// Try Again after a full server: still the same create.
    @Test func tryAgainAfterARefusedRepeatOnlyRepeats() async throws {
        let world = World([.refuse(Self.noAnswer), .refuse(RemoteCreateWaitTests.tooMany)])
        let tab = try await world.losing()
        defer { tab.bridge.close() }
        await tab.clock.advance(by: .seconds(1))
        #expect(await tab.stopped()?.connection == .stopped(.createFailed(RemoteCreateWaitTests.tooMany)))
        tab.bridge.retryNow()
        #expect(try await opened(tab, world).terminalID == "new1")
        #expect(Set(world.bodies().compactMap(\.requestID)).count == 1)
    }

    @Test func aCreateThatWasNeverSentIsNotRepeated() async throws {
        let world = World([.refuse(RemoteSlotCreateTests.refusedConnection)])
        let tab = world.harness.tab(Harness.byHand)
        #expect(await tab.stopped()?.connection == .stopped(.createFailed(RemoteSlotCreateTests.refusedConnection)))
        #expect(world.server.createCount == 1)
        #expect(world.reports.buffered.isEmpty)
    }

    /// Another program of this Mac, or another Mac, copied the label.
    @Test func onlyThisAppsOwnTerminalIsTaken() async throws {
        let world = World([.lose])
        let tab = try await world.losing()
        world.server.update("new1") { $0.creator = .device(name: "Other", keyHash: "ffee") }
        world.server.change { $0.capabilities = [] }
        await tab.clock.advance(by: .seconds(1))
        await expectStops(tab, world)
    }

    // MARK: - Closed meanwhile

    @Test func closingWhileItWaitsReportsAndSendsNothing() async throws {
        let world = World([.refuse(Self.noAnswer)])
        let tab = try await world.losing()
        let retry = try #require(tab.bridge.pendingAttach)
        tab.bridge.close()
        await tab.clock.advance(by: .seconds(1))
        try #require(await awaitBounded { await retry.value })
        #expect(world.reports.buffered == [.unanswered])
        #expect(world.server.createCount == 1)
    }

    @Test func closingWhileItLooksSendsNothing() async throws {
        let world = World([.refuse(Self.noAnswer)])
        let tab = try await world.losing()
        world.server.holdNextLookup()
        await tab.clock.advance(by: .seconds(1))
        try #require(await world.server.lookups.next() != nil)
        let look = try #require(tab.bridge.pendingAttach)
        tab.bridge.close()
        world.server.releaseLookup()
        try #require(await awaitBounded { await look.value })
        #expect(world.reports.buffered == [.unanswered])
        #expect(world.server.createCount == 1)
    }

    @Test func closingDuringARepeatPassesItsID() async throws {
        let world = World([.refuse(Self.noAnswer), .hold])
        let tab = try await world.losing()
        _ = await world.server.creates.next()
        await tab.clock.advance(by: .seconds(1))
        try #require(await world.server.creates.next() != nil)
        let create = try #require(tab.bridge.pendingAttach)
        tab.bridge.close()
        world.server.answerHeld(.make(nil))
        try #require(await awaitBounded { await create.value })
        #expect(world.reports.buffered == [.unseen("new1"), .unanswered])
        #expect(world.server.inner.opens.buffered.isEmpty)
    }

    // MARK: - A Project's Tab

    @Test func aProjectTabLooksFirstAndThenRepeatsItsID() async throws {
        let world = World([.refuse(Self.noAnswer)])
        let tab = try await world.losing(Harness.slot())
        defer { tab.bridge.close() }
        await tab.clock.advance(by: .seconds(1))
        let found = try #require(await tab.obtained())
        #expect(found.slotResolution == .created, "its command is typed")
        let bodies = world.bodies()
        #expect(bodies.count == 2 && bodies[0].requestID != nil && bodies[0].requestID == bodies[1].requestID)
        #expect(world.server.lookups.buffered.count == 3, "before each create, and after the repeat")
    }

    /// The look comes back empty, and only then the server begins the first.
    private func listingTooEarly(_ change: (inout TerminalInfo) -> Void = { _ in }) async throws -> (World, RemoteTerminalSnapshot) {
        let world = World([.late, .hold])
        let tab = try await world.losing(Harness.slot())
        defer { tab.bridge.close() }
        await tab.clock.advance(by: .seconds(1))
        _ = await world.server.creates.next()
        try #require(await world.server.creates.next() != nil)
        world.server.finishLate()
        world.server.update("new1", change)
        world.server.answerHeld(.make(nil))
        return (world, try #require(await tab.obtained()))
    }

    @Test func aServerThatListsTooEarlyMakesOneTerminal() async throws {
        let (world, found) = try await listingTooEarly()
        #expect(found.terminalID == "new1")
        #expect(found.slotResolution == .created)
        #expect(world.server.madeCount == 1)
    }

    @Test func aRepeatedTerminalSomebodyUsedGetsNoCommand() async throws {
        let (world, found) = try await listingTooEarly { $0.lastInputAt = Date(timeIntervalSince1970: 1) }
        #expect(found.terminalID == "new1")
        #expect(found.slotResolution == .reconnected)
        #expect(found.isNewTerminalUncertain, "its Tab says that the command was not typed")
        #expect(world.server.madeCount == 1)
    }

    @Test func aRepeatedTerminalThatEndedGetsNoCommand() async throws {
        let (world, found) = try await listingTooEarly { $0.state = .exited(code: 0) }
        #expect(found.terminalID == "new1")
        #expect(found.slotResolution == .reconnected)
        #expect(world.server.madeCount == 1)
    }

    @Test func afterTheLimitAProjectTabUsesANewID() async throws {
        let world = World([.refuse(Self.noAnswer)])
        let tab = try await world.losing(Harness.slot())
        defer { tab.bridge.close() }
        tab.clock.setWallClock(tab.clock.now.addingTimeInterval(480))
        await tab.clock.advance(by: .seconds(1))
        #expect(await tab.obtained()?.slotResolution == .created)
        #expect(Set(world.bodies().compactMap(\.requestID)).count == 2)
        #expect(world.server.madeCount == 1)
    }

    /// The Tab shows another device's terminal, and its own create may still
    /// start one: the registry looks for that.
    @Test func aProjectTabThatShowsAnotherOnesTerminalReportsItsLostCreate() async throws {
        let world = World([.late])
        let tab = try await world.losing(Harness.slot())
        defer { tab.bridge.close() }
        guard case .projectSlot(let slot) = Harness.slot() else { return }
        world.server.serve([Fixtures.slotInfo("theirs", creatorKey: "ffee", labels: slot.labels)])
        await tab.clock.advance(by: .seconds(1))
        #expect(await tab.obtained()?.terminalID == "theirs")
        #expect(await world.reports.next() == .unanswered)
        #expect(world.server.createCount == 1)
    }

    // MARK: - Start My Own

    private struct Own {
        let world: World
        let tab: Harness.Tab
        let ids = LockedTerminalIDs()

        func start(_ slot: ProjectSlotRequest = Fixtures.slot) { tab.bridge.startOwn(slot, onCreated: ids.callback()) }
    }

    /// Start My Own got no answer, and the Tab observes the other one again.
    private func losingOwn(_ answers: [ScriptedCreateServer.Answer], createOnce: Bool = true) async throws -> Own {
        let world = World(answers, createOnce: createOnce)
        world.server.serve([Fixtures.slotInfo("theirs", creatorKey: "ffee")])
        let own = Own(world: world, tab: world.harness.tab(.projectSlot(Fixtures.slot)))
        try #require(await own.tab.obtained()?.observedSlot != nil)
        try #require(await world.server.inner.opens.next()?.role == .observer)
        own.start()
        #expect(await own.ids.mailbox.next() == .some(nil))
        try #require(await world.server.inner.opens.next()?.terminalID == "theirs")
        return own
    }

    /// The first one worked, on any server, or the server begins it late.
    @Test(arguments: ["listed", "older server", "late"])
    func startMyOwnTwiceMakesOneTerminal(_ how: String) async throws {
        let own = try await losingOwn(how == "late" ? [.late, .hold] : [.lose], createOnce: how != "older server")
        defer { own.tab.bridge.close() }
        own.start()
        if how == "late" {
            _ = await own.world.server.creates.next()
            try #require(await own.world.server.creates.next() != nil)
            own.world.server.finishLate()
            own.world.server.answerHeld(.make(nil))
        }
        #expect(await own.ids.mailbox.next() == .some("new1"), "its command is typed")
        let open = try #require(await own.world.server.inner.opens.next())
        #expect(open.terminalID == "new1" && open.role == .controller)
        #expect(own.world.server.madeCount == 1)
        #expect(own.tab.bridge.snapshot.slotResolution == .created)
    }

    @Test func startMyOwnThatSomebodyUsedGetsNoCommand() async throws {
        let own = try await losingOwn([.lose])
        defer { own.tab.bridge.close() }
        own.world.server.update("new1") { $0.lastInputAt = Date(timeIntervalSince1970: 1) }
        own.start()
        #expect(await own.ids.mailbox.next() == .some(nil))
        #expect(await own.world.server.inner.opens.next()?.terminalID == "new1")
        #expect(own.world.server.madeCount == 1)
        #expect(own.tab.bridge.snapshot.slotResolution == .reconnected)
        #expect(own.tab.bridge.snapshot.isNewTerminalUncertain, "its Tab says that the command was not typed")
    }

    @Test func startMyOwnForAnEditedSlotIsANewCreate() async throws {
        let own = try await losingOwn([.refuse(Self.noAnswer)])
        defer { own.tab.bridge.close() }
        var edited = Fixtures.slot
        edited.workingDirectory = "~/Developer/Other"
        own.start(edited)
        #expect(await own.ids.mailbox.next() == .some("new1"))
        let bodies = own.world.bodies()
        #expect(bodies.count == 2 && bodies[0].requestID != bodies[1].requestID)
        #expect(bodies.last?.workingDirectory == "~/Developer/Other")
    }

    // MARK: - Which start of the server got it

    private func moment(_ wall: TimeInterval, up: Int? = nil) -> RemoteSentCreate.Moment {
        .init(wall: Date(timeIntervalSince1970: 1_000 + wall), uptime: .seconds(up ?? Int(wall)))
    }

    private func sent(at now: RemoteSentCreate.Moment, instanceID: String? = nil) -> RemoteSentCreate {
        RemoteSentCreate(body: CreateTerminalRequest(labels: ["a": "b"]), sentAt: now, carriesID: true, instanceID: instanceID)
    }

    private func info(_ instanceID: String?) -> ServerInfo {
        ServerInfo(name: "x", serverVersion: "1", keyHash: "aa", capabilities: [ServerCapability.terminalsCreateOnce], instanceID: instanceID)
    }

    @Test func aServerThatDidNotSayWhichStartItIsGetsNoRepeat() {
        let now = moment(0)
        #expect(!sent(at: now).canBeRepeated(on: info("start1"), at: now))
        #expect(!sent(at: now).canBeRepeated(on: info(nil), at: now))
        #expect(sent(at: now, instanceID: "start1").canBeRepeated(on: info("start1"), at: now))
    }

    /// A late answer could come from the next start.
    @Test func onlyAnEarlyAnswerSaysWhichStartGotIt() {
        var create = sent(at: moment(0), instanceID: nil)
        // Late by either clock, or by a wall clock that was set back.
        for late in [moment(6), moment(6, up: 1), moment(1, up: 6), moment(-1, up: 1)] {
            create.noteServer(info("late"), at: late)
            #expect(create.instanceID == nil)
        }
        create.noteServer(info("start1"), at: moment(1))
        #expect(create.instanceID == "start1")
    }

    @Test func aKnownStartIsNotReplaced() {
        var create = sent(at: moment(0), instanceID: "old")
        create.noteServer(info("start1"), at: moment(1))
        #expect(create.instanceID == "old")
        #expect(!create.canBeRepeated(on: info("start1"), at: moment(2)))
        #expect(create.canBeRepeated(on: info("old"), at: moment(2)))
    }

    @Test func theLimitCountsOnBothClocks() {
        let create = sent(at: moment(0))
        #expect(create.isRemembered(at: moment(479)))
        #expect(!create.isRemembered(at: moment(480, up: 10)), "asleep")
        #expect(!create.isRemembered(at: moment(100, up: 480)), "set back a little")
        #expect(!create.isRemembered(at: moment(-1, up: 10)), "set back before the sending")
    }

    @Test func theLimitIsShorterThanBelfrysMemory() {
        #expect(RemoteSentCreate.limit == 480)
        #expect(CreateRequestID.window == 600)
    }

    // MARK: - Belfry itself

    /// Passes every call on, but loses the answer to the first create.
    private final class LosingChannel: RemoteGatewayChannel, @unchecked Sendable {
        let client: GatewayClient
        let creates = AsyncMailbox<CreateTerminalRequest>()
        private let hidesList: Bool
        private let lock = NSLock()
        private var count = 0

        init(_ client: GatewayClient, hidesList: Bool) {
            self.client = client
            self.hidesList = hidesList
        }

        func awaitConnected() async -> GatewayClient.Status { await client.awaitConnected() }
        func lastInstanceID(pin: String) -> String? { client.lastInstanceID(pin: pin) }

        func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, since: UInt64?, advertisement: ClientAdvertisement?, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle {
            client.openRemoteStream(target: target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, advertisement: advertisement, events: events)
        }

        func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
            let reply = try await client.call(call)
            switch call {
            case .create(_, let body):
                creates.put(body)
                if lock.withLock({ count += 1; return count }) == 1 { throw RemoteSlotCreateFixtures.noAnswer }
            case .terminals where hidesList && lock.withLock({ count }) == 1:
                return .terminals([])
            default: break
            }
            return reply
        }
    }

    /// Found in the list, or, had the list been too early, by its id.
    @Test(arguments: [false, true], [RemoteTerminalRequest.create(workingDirectory: nil, command: nil, labels: [:]), RemoteCreateWaitHarness.slot()])
    func aRepeatedCreateStartsOneTerminal(listsTooEarly: Bool, _ request: RemoteTerminalRequest) async throws {
        let server = try await EndToEndHarness(instanceID: "start1")
        _ = await server.call(.info(server.target))
        #expect(server.client.lastInstanceID(pin: server.target.pin) == "start1")
        let channel = LosingChannel(server.client, hidesList: listsTooEarly)
        let harness = Harness(channel, server: RemoteServerRef(pin: server.target.pin, name: "loopback"))
        let tab = harness.tab(request)
        let lost = await tab.states.next { $0.connection != .connecting }?.connection
        #expect(lost == .reconnecting(attempt: 1))
        #expect(await tab.clock.waitForSleepers(1))
        await tab.clock.advance(by: .seconds(1))
        let live = await tab.states.next { $0.connection == .live(.controller) || $0.connection == .stopped(.gone) || $0.connection == Self.failed }
        #expect(live?.connection == .live(.controller))
        let terminals = await server.provider.terminals()
        #expect(terminals.map(\.id) == [live?.terminalID])
        #expect(channel.creates.buffered.count == (listsTooEarly ? 2 : 1))
        tab.bridge.close()
        await server.shutdown()
    }
}
