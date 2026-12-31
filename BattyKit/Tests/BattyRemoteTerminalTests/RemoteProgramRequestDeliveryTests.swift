// RemoteProgramRequestDeliveryTests.swift

@testable import BattyHostTestSupport
import BattyChannelCore
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Frames in, frames out: the bridge, the Tab and the store together.
@MainActor
struct RemoteProgramRequestDeliveryTests {
    private typealias Frames = RemoteTerminalBridgeProgramRequestFixtures.Frames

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
            store.wireProgramRequests(tab)
            tab.remoteBridge?.handleResize(RemoteTerminalBridgeFixtures.grid)
            open = try #require(await channel.opens.next())
            await tab.remoteBridge?.pendingAttach?.value
            open.events(.frame(.replayEnd))
        }

        func frame(_ frames: StreamFrame...) {
            for frame in frames { open.events(.frame(frame)) }
        }

        func request(_ id: String, _ verb: ChannelVerb, _ args: [String: ChannelJSON] = [:]) throws -> StreamFrame {
            let body = try ChannelRequest(verb: verb.rawValue, args: args).encoded()
            return Frames.request(id, String(decoding: body, as: UTF8.self))
        }

        func answer(_ id: String) throws -> ChannelAnswer? {
            try RemoteTerminalBridgeLinkRequestFixtures.replies(open.handle)
                .first { $0.id == id && $0.answer == .done }?.body
                .map { try ChannelAnswer.decode(Data($0.utf8)) }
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

    @Test func anEditIsDoneOnceAndOnlyAfterProceed() async throws {
        let live = try await live()
        live.frame(try live.request("a", .sessionRename, ["name": .string("Help Desk")]))
        await mainTurn()
        #expect(live.session.title == "Client work")
        live.frame(Frames.proceed("a"))
        await mainTurn()
        #expect(live.session.title == "Help Desk")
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
                   try live.request("a", .sessionRename, ["name": .string("Help Desk")]), Frames.proceed("a"), Frames.cancelled("a"))
        await mainTurn()
        #expect(live.store.bellFeed.entries.isEmpty)
        #expect(live.session.title == "Client work")
        #expect(try live.answer("n1") == nil && live.answer("a") == nil)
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

    /// The main actor is too late for the server: nothing may be done any more.
    @Test func aRequestTheMainActorNeverGotToIsNotDone() async throws {
        let live = try await live()
        let held = AsyncMailbox<RemoteProgramRequestEvent>()
        live.tab.remote?.onProgramRequest = { held.put($0) }
        live.frame(try live.request("a", .sessionRename, ["name": .string("Help Desk")]), Frames.proceed("a"))
        let event = try #require(await held.next())
        #expect(try await timeUp(live).status == .failed)
        live.store.programRequestChanged(event, on: live.tab)
        #expect(live.session.title == "Client work")
        #expect(live.open.handle.sent.buffered.isEmpty)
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
