// RemoteProgramRequestDeliveryTests.swift

import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Frames in, frames out: the bridge, the Tab and the store together.
@MainActor
struct RemoteProgramRequestDeliveryTests {
    private typealias Frames = RemoteTerminalBridgeProgramRequestTests.Frames

    private let fixture = ProgramChangeFixture()

    /// Everything queued on the main queue so far has run after this.
    private func mainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    @MainActor
    private final class Live {
        let fixture: ProgramChangeFixture
        let channel = FakeRemoteChannel()
        let tab: TabRuntime
        let session: SessionRuntime
        let store: AppStateStore
        var open: FakeRemoteChannel.Open

        init(_ fixture: ProgramChangeFixture) async throws {
            self.fixture = fixture
            tab = fixture.requestingTab(channel: channel)
            session = fixture.session([fixture.localTab(), tab])
            let other = fixture.session([fixture.localTab()], title: "Other")
            store = fixture.store([other, session])
            store.windows[0].selectedSessionID = other.id
            store.programChangePreparer = ProgramChangeFixture.renaming(store)
            store.wireProgramRequests(tab)
            tab.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
            open = try #require(await channel.opens.next())
            await tab.remoteBridge?.pendingAttach?.value
            open.events(.frame(.replayEnd))
        }

        func frame(_ frames: StreamFrame...) {
            for frame in frames { open.events(.frame(frame)) }
        }

        func request(_ id: String, _ verb: ChannelVerb, _ args: [String: ChannelJSON] = [:], requester: String = "claude") throws -> StreamFrame {
            let body = try ChannelRequest(verb: verb.rawValue, args: args).encoded()
            return Frames.request(id, String(decoding: body, as: UTF8.self), requester: requester)
        }

        var offers: RemoteRequestOffers { tab.remote!.requestOffers }

        func answer(_ id: String) throws -> ChannelAnswer? {
            try RemoteTerminalBridgeLinkRequestTests.replies(open.handle)
                .first { $0.id == id && $0.answer == .done }?.body
                .map { try ChannelAnswer.decode(Data($0.utf8)) }
        }

        /// A new stream, live, with nothing applied on the main actor in between.
        func reconnect() async throws {
            tab.remoteBridge?.reattach(role: .controller)
            open = try #require(await channel.opens.next())
            await tab.remoteBridge?.pendingAttach?.value
            open.events(.frame(.replayEnd))
        }
    }

    private func live() async throws -> Live {
        let live = try await Live(fixture)
        await mainTurn()
        #expect(live.tab.remote?.connection == .live(.controller))
        return live
    }

    @Test func aNotificationIsPostedOnceAndOnlyAfterProceed() async throws {
        let live = try await live()
        live.frame(try live.request("n1", .notify, ["title": .string("Tests passed")]))
        await mainTurn()
        #expect(live.store.bellFeed.entries.isEmpty)
        live.frame(Frames.proceed("n1"), Frames.proceed("n1"))
        await mainTurn()
        #expect(live.store.bellFeed.entries.count == 1)
        #expect(live.store.bellFeed.entries.first?.tabID == live.tab.id)
        #expect(try live.answer("n1")?.status == .ok)
        live.frame(Frames.cancelled("n1"))
        await mainTurn()
        #expect(live.store.bellFeed.entries.count == 1)
    }

    @Test func noOfferBeforeProceed() async throws {
        let live = try await live()
        live.frame(try live.request("a", .projectCreate, ProgramChangeFixture.asking()))
        await mainTurn()
        #expect(live.offers.offer == nil)
        live.frame(Frames.proceed("a"))
        await mainTurn()
        let offer = try #require(live.offers.offer)
        #expect(offer.requester == "claude")
        #expect(try live.answer("a") == nil)
        live.offers.allow(offer.id)
        #expect(live.session.title == "Help Desk")
        #expect(try live.answer("a")?.status == .ok)
    }

    @Test func anEditIsDoneOnceAndOnlyAfterProceed() async throws {
        let live = try await live()
        live.frame(try live.request("a", .sessionRename, ["name": .string("Help Desk")]))
        await mainTurn()
        #expect(live.session.title == "Client work")
        live.frame(Frames.proceed("a"))
        await mainTurn()
        #expect(live.session.title == "Help Desk" && live.offers.offer == nil)
        #expect(try live.answer("a")?.status == .ok)
        live.store.renameSession(id: live.session.id, to: "My own name")
        live.frame(Frames.proceed("a"))
        await mainTurn()
        #expect(live.session.title == "My own name")
        // Withdrawn before Batty looked at it.
        live.frame(try live.request("b", .sessionRename, ["name": .string("Help Desk")]), Frames.proceed("b"), Frames.cancelled("b"))
        await mainTurn()
        #expect(live.session.title == "My own name")
    }

    @Test func aCancelBetweenTheHopsDoesNothing() async throws {
        let live = try await live()
        live.frame(try live.request("n1", .notify, ["title": .string("Tests passed")]), Frames.proceed("n1"), Frames.cancelled("n1"),
                   try live.request("a", .projectCreate, ProgramChangeFixture.asking()), Frames.proceed("a"), Frames.cancelled("a"))
        await mainTurn()
        #expect(live.store.bellFeed.entries.isEmpty)
        #expect(live.offers.offer == nil)
        // No question was shown, so none was withdrawn.
        #expect(live.offers.pauseSeconds == nil)
        #expect(try live.answer("n1") == nil)
    }

    @Test func aDropAndReconnectInOneSnapshotWithdraws() async throws {
        let live = try await live()
        live.frame(try live.request("a", .projectCreate, ProgramChangeFixture.asking()), Frames.proceed("a"))
        await mainTurn()
        #expect(live.offers.offer != nil)
        try await live.reconnect()
        await mainTurn()
        #expect(live.tab.remote?.connection == .live(.controller))
        #expect(live.offers.offer == nil)
        #expect(live.session.title == "Client work")
        #expect(live.offers.pauseSeconds == nil)
        live.frame(try live.request("b", .projectCreate, ProgramChangeFixture.asking()), Frames.proceed("b"))
        await mainTurn()
        #expect(live.offers.offer != nil)
    }

    /// Belfry has its answer then, so only the lost stream can end the question.
    @Test func aQuestionAnsweredWaitingEndsWithItsStreamToo() async throws {
        let live = try await live()
        live.frame(try live.request("a", .projectCreate, ProgramChangeFixture.asking()), Frames.proceed("a"))
        await mainTurn()
        #expect(try await timeUp(live).status == .waiting)
        #expect(live.offers.offer != nil)
        try await live.reconnect()
        await mainTurn()
        #expect(live.offers.offer == nil)
    }

    private struct NoAnswer: Error {}

    /// 100 s after `received`: the answer the bridge sends by itself.
    private func timeUp(_ live: Live) async throws -> ChannelAnswer {
        #expect(await fixture.clock.waitForSleepers(1))
        try #require(await fixture.clock.advance(by: RemoteProgramRequestInbox.answerLimit) >= 1)
        while let frame = await live.open.handle.sent.next() {
            if case .clientReply(let reply) = frame, reply.answer == .done {
                return try ChannelAnswer.decode(Data(try #require(reply.body).utf8))
            }
        }
        throw NoAnswer()
    }

    private func askToRename(_ id: String, to name: String = "Help Desk", on live: Live) async throws {
        live.frame(try live.request(id, .projectCreate, ProgramChangeFixture.asking(name)), Frames.proceed(id))
        await mainTurn()
    }

    @Test func allowAfterWaitingPerformsOnceAndSendsNothing() async throws {
        let live = try await live()
        try await askToRename("a", on: live)
        #expect(try await timeUp(live).status == .waiting)
        let id = try #require(live.offers.offer).id
        live.frame(Frames.cancelled("a", .timedOut))
        await mainTurn()
        live.offers.allow(id)
        live.offers.allow(id)
        #expect(live.session.title == "Help Desk")
        #expect(live.open.handle.sent.buffered.isEmpty)
        #expect(!live.offers.isBusy)
    }

    /// The main actor is too late for the server: nothing may be shown or done any more.
    @Test func aRequestTheMainActorNeverGotToIsNeverShown() async throws {
        let live = try await live()
        let held = AsyncMailbox<RemoteProgramRequestEvent>()
        live.tab.remote?.onProgramRequest = { held.put($0) }
        try await askToRename("a", on: live)
        let event = try #require(await held.next())
        #expect(try await timeUp(live).status == .failed)
        live.store.programRequestChanged(event, on: live.tab)
        #expect(live.offers.offer == nil && !live.offers.isBusy)
        #expect(live.session.title == "Client work")
        #expect(live.open.handle.sent.buffered.isEmpty)
    }

    @Test func waitingNamesThisMacLikeEveryOtherAnswer() async throws {
        let live = try await live()
        live.frame(try live.request("n", .id), Frames.proceed("n"))
        await mainTurn()
        let told = try #require(try live.answer("n"))
        _ = await live.open.handle.sent.next { if case .clientReply(let reply) = $0 { reply.answer == .done } else { false } }
        try await askToRename("a", on: live)
        let waiting = try await timeUp(live)
        #expect(waiting.status == .waiting)
        #expect(waiting.mac == told.mac && waiting.mac != nil)
        #expect(waiting.app == told.app)
    }

    // MARK: The server gives up first

    @Test func aTimedOutRequestLeavesTheQuestion() async throws {
        let live = try await live()
        try await askToRename("a", on: live)
        let offer = try #require(live.offers.offer)
        live.offers.openQuestion()
        live.frame(Frames.cancelled("a", .timedOut))
        await mainTurn()
        #expect(live.offers.offer == offer && live.offers.isQuestionOpen)
        try await askToRename("b", to: "Other name", on: live)
        #expect(try live.answer("b")?.status == .busy)
        #expect(live.offers.offer == offer)
    }

    @Test func allowAfterATimeoutPerformsOnceAndSendsNothing() async throws {
        let live = try await live()
        try await askToRename("a", on: live)
        live.frame(Frames.cancelled("a", .timedOut))
        await mainTurn()
        let id = try #require(live.offers.offer).id
        live.offers.allow(id)
        live.offers.allow(id)
        #expect(live.session.title == "Help Desk")
        #expect(try live.answer("a") == nil)
    }

    @Test func aTimeoutCostsNoPause() async throws {
        let live = try await live()
        try await askToRename("a", on: live)
        live.frame(Frames.cancelled("a", .timedOut))
        await mainTurn()
        #expect(live.offers.pauseSeconds == nil)
        live.offers.decline(try #require(live.offers.offer).id)
        try await askToRename("b", on: live)
        #expect(live.offers.offer != nil)
    }

    @Test func aTimeoutBeforeTheClaimShowsNothing() async throws {
        let live = try await live()
        live.frame(try live.request("a", .projectCreate, ProgramChangeFixture.asking()), Frames.proceed("a"), Frames.cancelled("a", .timedOut))
        await mainTurn()
        #expect(live.offers.offer == nil && !live.offers.isBusy)
        #expect(try live.answer("a") == nil)
    }

    @Test(arguments: [ClientRequestCancelReason.callerGone, .unknown("later"), nil])
    func aProgramThatWithdrawsTakesItsQuestionAway(reason: ClientRequestCancelReason?) async throws {
        let live = try await live()
        try await askToRename("a", on: live)
        live.frame(Frames.cancelled("a", reason))
        await mainTurn()
        #expect(live.offers.offer == nil)
        #expect(live.offers.pauseSeconds == 30)
    }

    @Test func theSettingIsReadForEachRequest() async throws {
        let live = try await live()
        let defaults = fixture.testDefaults.defaults
        live.frame(try live.request("a", .id), Frames.proceed("a"))
        await mainTurn()
        RemoteHostRequestPolicyStore.setProgramPolicy(.never, pin: ProgramChangeFixture.server.pin, defaults: defaults)
        live.frame(try live.request("b", .id), Frames.proceed("b"))
        await mainTurn()
        RemoteHostRequestPolicyStore.setProgramPolicy(.allow, pin: ProgramChangeFixture.server.pin, defaults: defaults)
        live.frame(try live.request("c", .id), Frames.proceed("c"))
        await mainTurn()
        #expect(try ["a", "b", "c"].map { try live.answer($0)?.status } == [.ok, .off, .ok])
    }

    @Test func controlMovedCostsTheProgramNothing() async throws {
        let live = try await live()
        live.frame(try live.request("a", .projectCreate, ProgramChangeFixture.asking()), Frames.proceed("a"))
        await mainTurn()
        live.frame(Frames.cancelled("a", .controlMoved))
        await mainTurn()
        #expect(live.offers.offer == nil)
        #expect(live.offers.pauseSeconds == nil)
        #expect(try live.answer("a") == nil)
    }

    @Test func aWithdrawnQuestionCostsThirtySeconds() async throws {
        let live = try await live()
        live.frame(try live.request("a", .projectCreate, ProgramChangeFixture.asking()), Frames.proceed("a"))
        await mainTurn()
        live.frame(Frames.cancelled("a"))
        await mainTurn()
        #expect(live.offers.offer == nil)
        // Its present name: without the pause the answer would tell that it is right.
        live.frame(try live.request("b", .projectCreate, ProgramChangeFixture.asking("Client work")), Frames.proceed("b"))
        await mainTurn()
        let answer = try #require(try live.answer("b"))
        #expect(answer.status == .failed)
        #expect(answer.message == "the last question was withdrawn; try again in 30 s")
        #expect(live.offers.offer == nil)

        try await live.reconnect()
        await fixture.clock.advance(by: .seconds(29))
        #expect(live.offers.pauseSeconds == 1)
        await fixture.clock.advance(by: .seconds(1))
        live.frame(try live.request("c", .projectCreate, ProgramChangeFixture.asking()), Frames.proceed("c"))
        await mainTurn()
        #expect(live.offers.offer != nil)
    }

    @Test func anAnsweredQuestionCostsNothing() async throws {
        let live = try await live()
        live.frame(try live.request("a", .projectCreate, ProgramChangeFixture.asking()), Frames.proceed("a"))
        await mainTurn()
        live.offers.decline(try #require(live.offers.offer).id)
        live.frame(Frames.cancelled("a"))
        await mainTurn()
        #expect(try live.answer("a")?.status == .declined)
        #expect(live.offers.pauseSeconds == nil)
    }

    @Test func tellVerbsAreNotDelayed() async throws {
        let live = try await live()
        live.frame(try live.request("a", .projectCreate, ProgramChangeFixture.asking()), Frames.proceed("a"))
        await mainTurn()
        live.frame(Frames.cancelled("a"), try live.request("b", .id), Frames.proceed("b"))
        await mainTurn()
        #expect(live.offers.pauseSeconds == 30)
        #expect(try live.answer("b")?.status == .ok)
    }

    /// Two requests with one envelope id: ending the second leaves the first one's question alone.
    @Test func aRepeatedEnvelopeIDEndsOnlyItsOwnRequest() async throws {
        let live = try await live()
        let body = String(decoding: try ChannelRequest(verb: "project.create", args: ProgramChangeFixture.asking()).encoded(), as: UTF8.self)
        live.frame(Frames.request("a", body), Frames.proceed("a"), Frames.request("b", body), Frames.proceed("b"))
        await mainTurn()
        #expect(try live.answer("b")?.status == .busy)
        live.frame(Frames.cancelled("b"))
        await mainTurn()
        #expect(live.offers.offer != nil)
    }

    @Test(arguments: ["batty", "batty-beta"])
    func battysOwnNameIsNotShown(_ name: String) async throws {
        let live = try await live()
        live.frame(try live.request("a", .projectCreate, ProgramChangeFixture.asking(), requester: name), Frames.proceed("a"))
        await mainTurn()
        let offer = try #require(live.offers.offer)
        #expect(offer.requester == nil)
        #expect(offer.serverName == ProgramChangeFixture.server.name)
    }

    /// A request that nobody hears would end as "it may have been done".
    @Test func everyRemoteTabIsHeardHoweverItOpened() throws {
        let f = try RemoteProjectFixture(startupCommand: nil)
        defer { f.testDefaults.tearDown(); try? FileManager.default.removeItem(at: f.base) }
        var terminals = 0
        func spec(_ server: RemoteServerRef) -> RemoteTabSpec {
            terminals += 1
            return RemoteTabSpec(server: server, request: .attach(terminalID: "t\(terminals)", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())
        }
        f.store.remoteTabSpecFactory = { server, _ in spec(server) }
        _ = try f.open()
        let fromProject = f.store.remoteTabs()
        let opened = try #require(f.store.openRemoteTerminal(spec(ProgramChangeFixture.server)))
        let pane = try #require(f.store.windows.flatMap(\.sessions).flatMap(\.tree.allPanes).first { $0.tabs.contains { $0 === opened } })
        let split = try #require(f.store.splitRemoteTerminal(spec(ProgramChangeFixture.server), from: pane.id, direction: .horizontal))
        #expect(!fromProject.isEmpty)
        #expect((fromProject + [opened, split]).allSatisfy { $0.remote?.onProgramRequest != nil })

        let restored = AppStateStore(
            preferences: f.defaults, projectsFileURL: f.base.appendingPathComponent("projects.json"),
            featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true),
            layoutSnapshot: HostLayoutSnapshot.capture(windows: f.store.windows) { _ in nil },
            remoteRestoreSpec: { RemoteTabSpec(server: $0, request: $1, channel: FakeRemoteChannel(), clock: TestClock()) })
        #expect(restored.remoteTabs().count == f.store.remoteTabs().count)
        #expect(restored.remoteTabs().allSatisfy { $0.remote?.onProgramRequest != nil })
    }
}
