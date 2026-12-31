// RemoteLostCreateTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Terminals a server made, or may have made, for a Tab that no longer waits
/// for them (#1204).
nonisolated struct RemoteLostCreateTests {
    typealias Harness = RemoteCreateWaitHarness
    typealias Fixtures = RemoteTerminalBridgeTests

    enum Report: Sendable, Equatable {
        case unseen(String)
        case unanswered
    }

    static let noAnswer = RemoteSlotCreateFixtures.noAnswer
    static let forbidden = GatewayCallError.belfry(.http(status: 403, message: "not permitted"))

    /// Tabs whose registry reports into the mailbox.
    private func harness(_ server: ScriptedCreateServer) -> (Harness, AsyncMailbox<Report>) {
        let harness = Harness(server)
        let reports = AsyncMailbox<Report>()
        harness.controls.reportLostCreates { _, id in reports.put(.unseen(id)) } onUnansweredCreate: { _ in reports.put(.unanswered) }
        return (harness, reports)
    }

    /// Closes the Tab during its create, which then gets `answer`.
    private func closeDuringCreate(_ tab: Harness.Tab, _ server: ScriptedCreateServer, answer: ScriptedCreateServer.Answer) async throws {
        _ = try #require(await server.creates.next())
        let create = try #require(tab.bridge.pendingAttach)
        tab.bridge.close()
        server.answerHeld(answer)
        try #require(await awaitBounded { await create.value })
    }

    @Test(arguments: [RemoteCreateWaitHarness.byHand, RemoteCreateWaitHarness.slot()])
    func aCreateAnsweredAfterTheTabClosedPassesItsID(_ request: RemoteTerminalRequest) async throws {
        let server = ScriptedCreateServer([.hold])
        let (harness, reports) = harness(server)
        try await closeDuringCreate(harness.tab(request), server, answer: .make(nil))
        #expect(reports.buffered == [.unseen("new1")])
    }

    @Test(arguments: [RemoteCreateWaitHarness.byHand, RemoteCreateWaitHarness.slot()])
    func aCreateWithoutAnAnswerAfterTheTabClosedSaysSo(_ request: RemoteTerminalRequest) async throws {
        let server = ScriptedCreateServer([.hold])
        let (harness, reports) = harness(server)
        try await closeDuringCreate(harness.tab(request), server, answer: .refuse(Self.noAnswer))
        #expect(reports.buffered == [.unanswered])
    }

    /// The server refused, or can't have got the create.
    @Test(arguments: [forbidden, RemoteSlotCreateTests.refusedConnection, RemoteCreateWaitTests.rateLimited(10), RemoteCreateWaitTests.recentSignIn])
    func aCreateThatStartedNothingAfterTheTabClosedSaysNothing(_ error: GatewayCallError) async throws {
        let server = ScriptedCreateServer([.hold])
        let (harness, reports) = harness(server)
        try await closeDuringCreate(harness.tab(), server, answer: .refuse(error))
        #expect(reports.buffered.isEmpty)
        #expect(server.createCount == 1)
    }

    @Test(arguments: [RemoteCreateWaitHarness.byHand, RemoteCreateWaitHarness.slot()])
    func aTabClosedBeforeItsCreateIsSentSendsNone(_ request: RemoteTerminalRequest) async throws {
        let server = ScriptedCreateServer()
        let (harness, reports) = harness(server)
        // A slot's lookup waits for the helper too: hold only the create's.
        server.holdNextLookup()
        if case .create = request { server.holdNextConnect() }
        let tab = harness.tab(request)
        if case .projectSlot = request {
            _ = try #require(await server.lookups.next())
            server.holdNextConnect()
            server.releaseLookup()
        }
        try #require(await server.connectHeld.next() != nil)
        let create = try #require(tab.bridge.pendingAttach)
        tab.bridge.close()
        server.releaseConnect()
        try #require(await awaitBounded { await create.value })
        #expect(server.createCount == 0)
        #expect(reports.buffered.isEmpty)
        #expect(harness.controls.creates.holderForTesting(pin: harness.server.pin) == nil)
    }

    @Test func aLateAnswerOpensNoStreamAndTypesNothing() async throws {
        let server = ScriptedCreateServer([.hold])
        let (harness, _) = harness(server)
        let tab = harness.tab()
        try await closeDuringCreate(tab, server, answer: .make(nil))
        #expect(server.inner.opens.buffered.isEmpty)
        #expect(tab.bridge.snapshot.terminalID == nil)
        #expect(tab.bridge.snapshot.slotResolution == nil)
        #expect(!tab.states.buffered.contains { $0.terminalID != nil || $0.slotResolution != nil })
    }

    @Test func aNewRemoteTerminalThatStopsWithoutAnAnswerSaysSoOnce() async throws {
        let server = ScriptedCreateServer([.refuse(Self.noAnswer)])
        let (harness, reports) = harness(server)
        let tab = harness.tab(Harness.byHand)
        // This server can't repeat a create, so the Tab only looks for it.
        try #require(await tab.clock.waitForSleepers(1))
        #expect(reports.buffered.isEmpty)
        await tab.clock.advance(by: .seconds(1))
        #expect(await tab.stopped()?.connection == .stopped(.createFailed(Self.noAnswer)))
        #expect(await reports.next() == .unanswered)
        tab.bridge.close()
        #expect(reports.buffered.isEmpty)
        #expect(server.createCount == 1)
    }

    @Test func aRefusedNewRemoteTerminalSaysNothing() async throws {
        let server = ScriptedCreateServer([.refuse(Self.forbidden)])
        let (harness, reports) = harness(server)
        let tab = harness.tab(Harness.byHand)
        #expect(await tab.stopped()?.connection == .stopped(.createFailed(Self.forbidden)))
        tab.bridge.close()
        #expect(reports.buffered.isEmpty)
    }

    /// A Project's Tab that lost its create's answer, and looks again after
    /// its backoff.
    private func looking(_ harness: Harness) async throws -> Harness.Tab {
        let tab = harness.tab(.projectSlot(Fixtures.slot))
        try #require(await tab.states.next { $0.connection == .reconnecting(attempt: 1) } != nil)
        try #require(await tab.clock.waitForSleepers(1))
        return tab
    }

    @Test func closingAProjectTabThatStillLooksSaysSo() async throws {
        let server = ScriptedCreateServer([.refuse(Self.noAnswer)])
        let (harness, reports) = harness(server)
        let tab = try await looking(harness)
        #expect(reports.buffered.isEmpty, "it looks by itself")
        tab.bridge.close()
        #expect(reports.buffered == [.unanswered])
        tab.bridge.close()
        #expect(reports.buffered == [.unanswered])
    }

    @Test func aProjectTabThatStopsWhileItLooksSaysSo() async throws {
        let server = ScriptedCreateServer([.refuse(Self.noAnswer)])
        let (harness, reports) = harness(server)
        let tab = try await looking(harness)
        defer { tab.bridge.close() }
        server.failLookups(.notPaired(pin: harness.server.pin))
        await tab.clock.advance(by: .seconds(1))
        #expect(await tab.stopped()?.connection == .stopped(.notPaired))
        #expect(await reports.next() == .unanswered)
    }

    @Test func aProjectTabThatFindsItsTerminalSaysNothing() async throws {
        let server = ScriptedCreateServer([.refuse(Self.noAnswer)])
        let (harness, reports) = harness(server)
        let tab = try await looking(harness)
        server.serve([Fixtures.slotInfo("lost")])
        await tab.clock.advance(by: .seconds(1))
        #expect(await tab.obtained()?.terminalID == "lost")
        tab.bridge.close()
        #expect(reports.buffered.isEmpty)
        #expect(server.createCount == 1)
    }

    @Test func quittingDuringACreateSaysNothing() async throws {
        let server = ScriptedCreateServer([.hold])
        let (harness, reports) = harness(server)
        let tab = harness.tab()
        _ = try #require(await server.creates.next())
        let create = try #require(tab.bridge.pendingAttach)
        tab.bridge.detach()
        // The fake answers a cancelled create, as the gateway client does.
        try #require(await awaitBounded { await create.value })
        #expect(reports.buffered.isEmpty)
    }

    // MARK: - Start My Own

    /// A Tab that observes another device's terminal and chose Start My Own.
    private func startingOwn(_ harness: Harness, _ server: ScriptedCreateServer) async throws -> Harness.Tab {
        server.serve([Fixtures.slotInfo("theirs", creatorKey: "ffee")])
        let tab = harness.tab(.projectSlot(Fixtures.slot))
        try #require(await tab.obtained()?.observedSlot != nil)
        try #require(await server.inner.opens.next()?.role == .observer)
        tab.bridge.startOwn(Fixtures.slot) { _ in }
        return tab
    }

    @Test func startMyOwnAnsweredAfterTheTabClosedPassesItsID() async throws {
        let server = ScriptedCreateServer([.hold])
        let (harness, reports) = harness(server)
        let tab = try await startingOwn(harness, server)
        try await closeDuringCreate(tab, server, answer: .make(nil))
        #expect(reports.buffered == [.unseen("new1")])
        #expect(server.inner.opens.buffered.isEmpty)
    }

    /// The Tab observes the other terminal again, or closed.
    @Test(arguments: [false, true])
    func startMyOwnWithoutAnAnswerSaysSo(closes: Bool) async throws {
        let server = ScriptedCreateServer([.hold])
        let (harness, reports) = harness(server)
        let tab = try await startingOwn(harness, server)
        defer { tab.bridge.close() }
        if closes {
            try await closeDuringCreate(tab, server, answer: .refuse(Self.noAnswer))
        } else {
            server.answerHeld(.refuse(Self.noAnswer))
            #expect(await server.inner.opens.next()?.terminalID == "theirs")
        }
        #expect(await reports.next() == .unanswered)
        #expect(reports.buffered.isEmpty)
    }

    // MARK: - Closed and opened again

    @Test func reopeningTheProjectDuringItsCreateMakesOneTerminal() async throws {
        let server = ScriptedCreateServer([.hold])
        let (harness, _) = harness(server)
        let first = harness.tab()
        _ = try #require(await server.creates.next())
        _ = await server.lookups.next()
        first.bridge.close()
        let second = harness.tab()
        defer { second.bridge.close() }
        _ = try #require(await server.lookups.next())
        server.answerHeld(.make(nil))
        let found = try #require(await second.obtained())
        #expect(found.terminalID == "new1")
        #expect(found.slotResolution == .created, "its command ran nowhere yet")
        #expect(server.createCount == 1)
    }

    /// The first Tab closed, and its terminal is there.
    private func lateTerminal(_ server: ScriptedCreateServer) async throws -> Harness {
        let (harness, reports) = harness(server)
        try await closeDuringCreate(harness.tab(.projectSlot(Fixtures.slot)), server, answer: .make(nil))
        try #require(reports.buffered == [.unseen("new1")])
        return harness
    }

    @Test func aLateTerminalThatWasUsedGetsNoCommand() async throws {
        let server = ScriptedCreateServer([.hold])
        let harness = try await lateTerminal(server)
        var used = Fixtures.slotInfo("new1")
        used.lastInputAt = Date(timeIntervalSince1970: 1)
        server.serve([used])
        let tab = harness.tab(.projectSlot(Fixtures.slot))
        defer { tab.bridge.close() }
        let found = try #require(await tab.obtained())
        #expect(found.slotResolution == .reconnected)
        #expect(found.isNewTerminalUncertain, "its Tab says that the command was not typed")
    }

    /// The Project was edited before it was opened again: its command isn't
    /// for the folder that terminal is in.
    @Test func aLateTerminalInAnotherFolderGetsNoCommand() async throws {
        let server = ScriptedCreateServer([.hold])
        let harness = try await lateTerminal(server)
        var edited = Fixtures.slot
        edited.workingDirectory = "~/Developer/Other"
        let tab = harness.tab(.projectSlot(edited))
        defer { tab.bridge.close() }
        let found = try #require(await tab.obtained())
        #expect(found.slotResolution == .reconnected)
        #expect(found.isNewTerminalUncertain, "its Tab says that the command was not typed")
    }

    /// It was opened from the Remote Terminals list meanwhile.
    @Test func aLateTerminalThatATabShowedGetsNoCommand() async throws {
        let server = ScriptedCreateServer([.hold])
        let harness = try await lateTerminal(server)
        harness.tab(.attach(terminalID: "new1", role: .observer)).bridge.close()
        let tab = harness.tab(.projectSlot(Fixtures.slot))
        defer { tab.bridge.close() }
        let found = try #require(await tab.obtained())
        #expect(found.slotResolution == .reconnected)
        #expect(!found.isNewTerminalUncertain)
    }

    @Test func aThirdTabGetsNoCommand() async throws {
        let server = ScriptedCreateServer([.hold])
        let harness = try await lateTerminal(server)
        let second = harness.tab(.projectSlot(Fixtures.slot))
        let made = try #require(await second.obtained())
        #expect(made.slotResolution == .created)
        #expect(!made.isNewTerminalUncertain)
        second.bridge.close()
        let third = harness.tab(.projectSlot(Fixtures.slot))
        defer { third.bridge.close() }
        let found = try #require(await third.obtained())
        #expect(found.slotResolution == .reconnected)
        #expect(!found.isNewTerminalUncertain)
        #expect(server.createCount == 1)
    }

    /// The first Tab closed, and its create never got an answer: only the
    /// next Tab can't tell whether the terminal is new.
    @Test func aTerminalOfAClosedTabsUnansweredCreateIsUncertainOnce() async throws {
        let server = ScriptedCreateServer([.hold])
        let (harness, _) = harness(server)
        try await closeDuringCreate(harness.tab(.projectSlot(Fixtures.slot)), server, answer: .refuse(Self.noAnswer))
        server.serve([Fixtures.slotInfo("lost")])
        for uncertain in [true, false] {
            let tab = harness.tab(.projectSlot(Fixtures.slot))
            let found = try #require(await tab.obtained())
            #expect(found.slotResolution == .reconnected)
            #expect(found.isNewTerminalUncertain == uncertain)
            tab.bridge.close()
        }
        #expect(server.createCount == 1)
    }
}
