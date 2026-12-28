// ProgramShowTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `terminal.show`, from the store to the new Tab: at once, without a question, and without taking
/// control from anybody.
@MainActor
struct ProgramShowTests {
    typealias Fixture = ProgramShowFixture
    private let f = Fixture()

    private static let notListed = "there is no such terminal, or this Mac may not see it"

    /// The role that the new Tab asks the server for.
    private func role(_ index: Int = 0) -> TerminalRole? {
        f.opened.indices.contains(index) ? f.opened[index].remoteBridge?.persistedRecord?.role : nil
    }

    // MARK: - On

    @Test func helloNamesIt() throws {
        let request = try ChannelRequest.validate(try ChannelRequest(verb: ChannelVerb.hello.rawValue).encoded())
        let data = try #require(f.store.answerProgramRequest(.success(request), from: f.tab.id, policy: .allow, mac: "Test MacBook"))
        let hello = try #require(try ChannelAnswer.decode(data).result(as: ChannelHello.self))
        #expect(hello.verbs.contains { $0.verb == "terminal.show" })
    }

    @Test func neverAnswersOffWithoutALookup() throws {
        try f.send(policy: .never)
        #expect(f.statuses == [.off])
        #expect(f.lookups == 0)
        f.expectNothingOpened()
    }

    // MARK: - Opening

    @Test func itOpensAtOnce() async throws {
        try await f.ask()
        #expect(f.statuses == [.ok])
        #expect(f.opened.count == 1)
        // Asked when the request came, and again right before the Tab opened.
        #expect(f.lookups == 2)
        #expect(f.store.bellFeed.entries.isEmpty && f.tab.unseenBellCount == 0 && f.tab.remote?.notice == nil)
        #expect(f.store.bellDecisionHistory.records.isEmpty)
    }

    @Test(arguments: [false, true])
    func itOpensBesideTheAskingTabWithoutFocus(isInFront: Bool) async throws {
        let window = f.store.windows[0]
        window.selectedSessionID = isInFront ? f.session.id : f.front.id
        f.pane.activeTabID = isInFront ? f.tab.id : f.before.id
        let (selected, active, focused) = (window.selectedSessionID, f.pane.activeTabID, f.session.tree.focusedPaneID)
        try await f.ask()
        #expect(f.statuses == [.ok])
        let new = try #require(f.opened.first)
        #expect(f.pane.tabs.map(\.id) == [f.before.id, f.tab.id, new.id, f.after.id])
        #expect(window.selectedSessionID == selected)
        #expect(f.pane.activeTabID == active)
        #expect(f.session.tree.focusedPaneID == focused)
        #expect(f.session.tree.allPanes.count == 1)

        let shown = try f.shown()
        #expect(shown == ChannelTerminalsShown.Terminal(terminalID: "theirs", tabID: new.id, paneID: f.pane.id, role: "controller", isNew: true))
        #expect(new.remote?.server == Fixture.server)
        #expect(new.remote?.terminalID == "theirs")
        #expect(new.remote?.terminalDescription == "Claude: website")
        let record = try #require(new.remoteBridge?.persistedRecord)
        #expect(record.role == .controller)
        #expect(record.agreed)
        #expect(record.agreedToControl)
    }

    @Test(arguments: [("right", SplitDirection.horizontal), ("down", .vertical)])
    func aSplitOpensWithoutFocus(placement: String, direction: SplitDirection) async throws {
        f.store.windows[0].selectedSessionID = f.session.id
        let (focused, active) = (f.session.tree.focusedPaneID, f.pane.activeTabID)
        try await f.ask(["placement": .string(placement)])
        let panes = f.session.tree.allPanes
        try #require(panes.count == 2)
        #expect(panes[0].tabs.map(\.id) == [f.before.id, f.tab.id, f.after.id])
        #expect(panes[1].tabs.map(\.id) == f.opened.map(\.id))
        guard case .split(_, let shownDirection, _, _, _) = f.session.tree.root else { Issue.record("no split"); return }
        #expect(shownDirection == direction)
        #expect(f.session.tree.focusedPaneID == focused)
        #expect(panes[0].activeTabID == active)
        #expect(try f.shown().paneID == panes[1].id)
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreed == true)
    }

    @Test func itOpensInTheAskingTabsSessionWhileAnotherIsInFront() async throws {
        try await f.ask()
        #expect(f.opened.count == 1)
        #expect(f.front.tree.allPanes.flatMap(\.tabs).count == 1)
        #expect(f.store.windows[0].selectedSessionID == f.front.id)
    }

    /// Moved while the server is asked for the first time, and for the second.
    @Test(arguments: [false, true])
    func aTabThatMovedToAnotherSessionTakesItAlong(beforeOpening: Bool) async throws {
        let gate = f.calls.gate("terminals")
        try f.send()
        let first = f.offers.latestLookup
        if !beforeOpening { f.moveTabToFront() }
        gate.put(.success(.terminals([Fixture.terminal()])))
        await first?.work?.value
        #expect(f.answers.isEmpty)
        if beforeOpening { f.moveTabToFront() }
        gate.put(.success(.terminals([Fixture.terminal()])))
        await f.lookedUp()
        #expect(f.statuses == [.ok])
        #expect(f.pane.tabs.count == 2)
        #expect(f.front.tree.allPanes[0].tabs.map { $0.remote?.terminalID } == [nil, "asking", "theirs"])
    }

    @Test func closingTheNewTabEndsNothing() async throws {
        try await f.ask()
        let new = try #require(f.opened.first)
        #expect(new.remoteBridge?.persistedRecord?.agreed == true)
        f.store.closeTab(id: new.id)
        #expect(f.opened.isEmpty)
        #expect(!f.calls.received.buffered.contains { ["terminate", "forget"].contains($0.kind) })
        #expect(f.store.windows[0].sessions.count == 2)
    }

    @Test func theNewTabIsNotMarkedForAgents() async throws {
        try await f.ask()
        #expect(f.opened.first?.openedByAgent == false)
    }

    @Test func theNewTabMayAskToo() async throws {
        try await f.ask()
        #expect(f.opened.first?.remote?.onProgramRequest != nil)
    }

    // MARK: - Refused

    private func expectRefused(_ why: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(f.statuses == [.failed], sourceLocation: sourceLocation)
        #expect(f.answers.first?.message == why, sourceLocation: sourceLocation)
        #expect(f.answers.first?.result == nil, sourceLocation: sourceLocation)
        #expect(f.store.bellFeed.entries.isEmpty, sourceLocation: sourceLocation)
        #expect(f.clock.pendingCount == 0, sourceLocation: sourceLocation)
        f.expectNothingOpened(sourceLocation: sourceLocation)
    }

    @Test func aTerminalOfAnotherServerIsRefused() async throws {
        var spec = RemoteTabSpec(server: Fixture.otherServer, request: .attach(terminalID: "elsewhere", role: .controller), channel: FakeRemoteChannel(), clock: f.clock)
        spec.acceptsProgramRequests = false
        let other = TabRuntime(hostBridgeFactory: .disabled, remote: spec)
        other.remote?.apply(RemoteTerminalSnapshot(terminalID: "elsewhere", connection: .live(.controller)))
        f.front.tree.allPanes[0].tabs[0] = other
        try await f.ask(["ids": .array([.string("elsewhere")])])
        expectRefused(Self.notListed)
        #expect(f.calls.received.buffered.allSatisfy { $0.target?.pin == Fixture.server.pin })
    }

    /// Not listed, the server's own, and another device's that ended: one answer, to the byte but for the id.
    @Test func missingAndInvisibleGetTheSameAnswer() async throws {
        let listings: [[TerminalInfo]] = [
            [], [Fixture.terminal(creator: .local(client: "belfry"))],
            [Fixture.terminal(state: .exited(code: 1), creator: .device(name: "MacBook", keyHash: "ffee"))],
            [Fixture.terminal(state: .unknown("frozen"), creator: .device(name: "MacBook", keyHash: "ffee"))],
        ]
        for listing in listings {
            f.serve(listing, permissions: ["controlOwn"])
            try await f.ask()
        }
        #expect(f.statuses == Array(repeating: .failed, count: listings.count))
        #expect(Set(f.answers.map(\.message)) == [Self.notListed])
        #expect(f.answers.allSatisfy { $0.result == nil && $0.field == nil })
        // Nor does it take longer: nothing is asked a second time.
        #expect(f.lookups == listings.count)
        f.expectNothingOpened()
    }

    @Test func anEndedTerminalIsRefused() async throws {
        f.serve([Fixture.terminal(state: .exited(code: 1))])
        try await f.ask()
        expectRefused("that terminal has ended")
    }

    @Test func aStateThisBattyDoesNotKnowIsRefused() async throws {
        f.serve([Fixture.terminal(state: .unknown("frozen"))])
        try await f.ask()
        expectRefused("that terminal is of a kind or in a state that this version of Batty doesn't know")
    }

    @Test func aSlowServerIsAFailure() async throws {
        let gate = f.calls.gate("terminals")
        try f.send()
        #expect(await f.clock.waitForSleepers(1))
        #expect(await f.clock.advance(by: .seconds(7)) == 0)
        #expect(f.answers.isEmpty)
        let timer = f.offers.latestLookup?.timer
        #expect(await f.clock.advance(by: .seconds(1)) == 1)
        await timer?.value
        expectRefused("couldn't ask the server about it")
        gate.put(.success(.terminals([Fixture.terminal()])))
        await f.lookedUp()
        expectRefused("couldn't ask the server about it")
    }

    @Test(arguments: ["terminals", "device"])
    func aServerThatRefusesIsAFailure(kind: String) async throws {
        f.calls.answer(kind, with: .failure(.belfry(.http(status: 500, message: "no"))))
        try await f.ask()
        expectRefused("couldn't ask the server about it")
    }

    @Test func aServerThatStopsAnsweringOpensNothing() async throws {
        let gate = f.calls.gate("terminals")
        try f.send()
        gate.put(.success(.terminals([Fixture.terminal()])))
        gate.put(.failure(.belfry(.http(status: 500, message: "no"))))
        await f.lookedUp()
        expectRefused("couldn't ask the server about it")
    }

    // MARK: - Shown already

    @Test(arguments: [TerminalRole.controller, .observer])
    func aTerminalShownHereIsNotOpenedAgain(role: TerminalRole) async throws {
        try await f.ask()
        let new = try #require(f.opened.first)
        new.remote?.apply(RemoteTerminalSnapshot(terminalID: "theirs", connection: .live(role)))
        let (lookups, bells) = (f.lookups, f.store.bellFeed.entries.count)
        try f.send()
        #expect(f.statuses == [.ok, .ok])
        #expect(try f.shown(1) == ChannelTerminalsShown.Terminal(terminalID: "theirs", tabID: new.id, paneID: f.pane.id, role: role.rawValue, isNew: false))
        #expect(f.lookups == lookups)
        #expect(f.store.bellFeed.entries.count == bells)
        #expect(f.opened.count == 1)
    }

    @Test func theAskingTerminalItselfIsShownAlready() throws {
        try f.send(["ids": .array([.string("asking")])])
        #expect(try f.shown() == ChannelTerminalsShown.Terminal(terminalID: "asking", tabID: f.tab.id, paneID: f.pane.id, role: "controller", isNew: false))
        #expect(f.lookups == 0)
    }

    /// A Tab whose terminal ended or was released there shows nothing any more.
    @Test func aStoppedTabDoesNotCountAsShown() async throws {
        try await f.ask()
        f.opened.first?.remote?.apply(RemoteTerminalSnapshot(terminalID: "theirs", connection: .stopped(.released)))
        try await f.ask()
        #expect(f.statuses == [.ok, .ok])
        #expect(f.opened.count == 2)
    }

    @Test(arguments: [false, true])
    func openedByHandMeanwhileItIsNotOpenedTwice(beforeOpening: Bool) async throws {
        let gate = f.calls.gate("terminals")
        try f.send()
        let first = f.offers.latestLookup
        func openByHand() {
            _ = f.pane.addRemoteTab(f.store.remoteTabSpecFactory(Fixture.server, .attach(terminalID: "theirs", role: .observer)), select: false)
        }
        if !beforeOpening { openByHand() }
        gate.put(.success(.terminals([Fixture.terminal()])))
        await first?.work?.value
        if beforeOpening { openByHand() }
        gate.put(.success(.terminals([Fixture.terminal()])))
        await f.lookedUp()
        #expect(f.statuses == [.ok])
        #expect(try f.shown().state == "shown")
        #expect(try f.shown().role == "observer")
        #expect(f.opened.count == 1)
    }

    // MARK: - Typing or watching

    private func expectWatches(_ index: Int = 0, sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(f.answers[index].status == .ok, sourceLocation: sourceLocation)
        #expect(try f.shown(index).role == "observer", sourceLocation: sourceLocation)
        #expect(role(index) == .observer, sourceLocation: sourceLocation)
    }

    @Test func aTerminalOfAnotherMacOpensToWatch() async throws {
        f.serve([Fixture.terminal(controller: "MacBook Pro")])
        try await f.ask()
        try expectWatches()
        f.serve([Fixture.terminal("made-there", creator: .device(name: "MacBook", keyHash: "ffee"))])
        try await f.ask(["ids": Fixture.ids("made-there")])
        try expectWatches(1)
    }

    @Test(arguments: [nil, RunMemberControlTests.otherStream])
    func aTerminalOfAnotherProgramOpensToWatch(stream: String?) async throws {
        var terminal = Fixture.terminal(controller: "This Mac")
        terminal.controllerStream = stream
        terminal.controlledBy = .device(name: "This Mac", keyHash: Fixture.myKey)
        f.serve([terminal])
        try await f.ask()
        try expectWatches()
    }

    @Test func aTerminalAnotherTabControlsKeepsItsControl() async throws {
        let holding = FakeRemoteChannel()
        let holder = try f.holdHere(channel: holding)
        try #require(await holding.opens.next()).events(.frame(.replayEnd))
        #expect(holder.remoteBridge?.snapshot.connection == .live(.controller))
        // As the server sees that Tab, and while it reconnects.
        var held = Fixture.terminal(controller: "This Mac")
        held.controlledBy = .device(name: "This Mac", keyHash: Fixture.myKey)
        for terminal in [held, Fixture.terminal()] {
            f.serve([terminal])
            try await f.ask()
            try expectWatches()
            #expect(holder.remoteBridge?.controlClaim != nil)
            #expect(holder.remoteBridge?.snapshot.connection == .live(.controller))
            let new = try #require(f.opened.first)
            #expect(new.remoteBridge?.persistedRecord?.agreedToControl == true, "Take Control stays the user's")
            f.store.closeTab(id: new.id)
            f.forgetAnswers()
        }
        holder.remoteBridge?.close()
    }

    /// An agent here types without holding control, so the server calls the terminal free.
    @Test func aTerminalOfAnAgentOpensToWatch() async throws {
        f.store.belfryClientName = "batty-test"
        var terminal = Fixture.terminal(client: "batty-test")
        terminal.labels = RemoteAgentLabels.createLabels(name: "build", reason: nil, agent: "claude")
        f.serve([terminal])
        try await f.ask()
        try expectWatches()
        #expect(f.store.remoteInputOwner(pin: Fixture.server.pin, terminalID: "theirs") == .agent)
    }

    @Test func withoutARecentSignInItOpensToWatchAndNoPageOpens() async throws {
        let kit = SignInKit()
        f.store.accountSignIn = kit.store
        var info = ServerInfo(name: "cameron", serverVersion: "1", keyHash: Fixture.server.pin, capabilities: [ServerCapability.streamIfUncontrolled])
        info.account = FakeOIDCServer.account
        f.calls.answer("info", with: .success(.info(info)))
        #expect(f.store.remoteSignInNeeded(pin: Fixture.server.pin) == nil)
        try await f.ask()
        #expect(f.store.remoteSignInNeeded(pin: Fixture.server.pin) != nil)
        try expectWatches()
        #expect(f.store.remoteSignInTask == nil && kit.presenter.urls.isEmpty)
        // Take Control signs in, also when only the creator may control it.
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreedToControl == true)
    }

    /// A Tab here still claims control, but the server gave it to somebody else.
    @Test func theServersAnswerCountsBeforeATabHere() async throws {
        try f.holdHere()
        f.serve([Fixture.terminal(controller: "MacBook Pro")])
        try await f.ask()
        try expectWatches()
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreedToControl == false)
    }

    /// The server still counts the stream of a Tab closed here, or of before a crash.
    @Test func thisAppsOwnLostStreamKeepsNobodyOut() async throws {
        f.store.belfryClientName = "batty-test"
        var terminal = Fixture.terminal(controller: "This Mac")
        terminal.controlledBy = .device(name: "This Mac", keyHash: Fixture.myKey)
        terminal.controllerStream = ControllerStreamName.of(GatewayStreamName.of(terminalID: terminal.id, client: "batty-test"))
        f.serve([terminal])
        try await f.ask()
        #expect(role() == .controller)
    }

    @Test func controlTakenBetweenTheLookupsOpensToWatch() async throws {
        let gate = f.calls.gate("terminals")
        try f.send()
        gate.put(.success(.terminals([Fixture.terminal()])))
        gate.put(.success(.terminals([Fixture.terminal(controller: "MacBook Pro")])))
        await f.lookedUp()
        try expectWatches()
    }

    /// Another terminal can get the id of one that ended.
    @Test func oneReplacedBetweenTheLookupsDoesNotOpen() async throws {
        let gate = f.calls.gate("terminals")
        try f.send()
        gate.put(.success(.terminals([Fixture.terminal()])))
        gate.put(.success(.terminals([Fixture.terminal(created: Fixture.created.addingTimeInterval(1))])))
        await f.lookedUp()
        expectRefused("that terminal isn't the same one any more")
    }

    @Test func onlyToWatchWhenTheProgramAsksForThat() async throws {
        try await f.ask(["mode": .string("observe")])
        try expectWatches()
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreed == true)
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreedToControl == false)
    }

    /// Without the permission, and with a Belfry that would take control from others.
    @Test func whereThisMacMayNotControlItOpensToWatch() async throws {
        f.serve([Fixture.terminal()], permissions: ["observeOthers"])
        try await f.ask()
        try expectWatches()
        f.serve([Fixture.terminal("second")], capabilities: [])
        try await f.ask(["ids": Fixture.ids("second")])
        try expectWatches(1)
    }

    /// The creator is this Mac's key.
    @Test func aTerminalOnlyItsCreatorControlsCanBeTypedIn() async throws {
        var terminal = Fixture.terminal()
        terminal.controllerPolicy = .creatorOnly
        f.serve([terminal])
        try await f.ask()
        #expect(role() == .controller)
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreedToControl == true)
    }

    @Test func anotherSessionsTabIsNeverMentionedToTheProgram() async throws {
        let theirs = try f.holdHere()
        try await f.ask()
        let shown = try f.shown()
        #expect(shown.state == "opened" && shown.role == "observer")
        #expect(shown.tabID == f.opened.first?.id)
        let text = String(decoding: try #require(f.bytes.first), as: UTF8.self)
        for secret in [theirs.id.uuidString, f.front.id.uuidString, "another Tab", "Other"] { #expect(!text.contains(secret), "\(secret)") }
    }

    // MARK: - The limit

    /// All or none, and what was refused doesn't count.
    @Test func aRequestOverTheLimitOpensNothing() async throws {
        let limit = AppStateStore.programSplitLimit
        let ids = (0..<limit + 4).map { "t\($0)" }
        f.serve(ids.map { Fixture.terminal($0) })
        func show(_ range: Range<Int>) async throws { try await f.ask(["ids": .array(ids[range].map { .string($0) })]) }
        try await show(0..<3)
        await f.clock.advance(by: .seconds(20))
        try await show(3..<8)
        #expect(f.statuses == [.ok, .ok] && f.opened.count == 8)
        await f.clock.advance(by: .seconds(10))
        try await show(8..<11)
        #expect(f.answers.last?.status == .failed)
        #expect(f.answers.last?.message == "too many new Panes and Tabs from this server; try again in 30 s")
        #expect(f.opened.count == 8 && f.tab.remote?.notice == nil)
        // One shown already takes no room.
        try await f.ask(["ids": Fixture.ids("t0", "t8", "t9")])
        #expect(f.answers.last?.status == .ok && f.opened.count == limit)
        try await show(10..<11)
        #expect(f.answers.last?.status == .failed && f.opened.count == limit)
        await f.clock.advance(by: .seconds(30))
        try await show(10..<13)
        #expect(f.answers.last?.status == .ok && f.opened.count == limit + 3)
    }
}
