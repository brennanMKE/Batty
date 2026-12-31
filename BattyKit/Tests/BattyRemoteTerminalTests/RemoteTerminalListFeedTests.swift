// RemoteTerminalListFeedTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A server's terminal list as it pushes it (#1317), over a stand-in for the gateway.
@MainActor
struct RemoteTerminalListFeedTests {
    private typealias Feed = RemoteTerminalListFeed

    @MainActor
    private final class Fixture {
        let data = FakeRemoteData()
        let clock = TestClock()
        var events: [Feed.Event] = []
        private(set) var feed: Feed!

        init(_ mode: Feed.Mode = .closed) {
            data.onSubscribe = { $0.holdsRequests = true }
            feed = Feed(server: RemoteDataFixtures.server, mode: mode, data: data, clock: clock) { [unowned self] in events.append($0) }
        }

        var newest: FakeRemoteSubscription { data.subscriptions[data.subscriptions.count - 1] }

        /// Of each list, in order, and whether only titles and times were new.
        var lists: [(ids: [String], onlyActivity: Bool)] {
            events.compactMap { if case .list(let list, let onlyActivity) = $0 { (list.terminals.map(\.id), onlyActivity) } else { nil } }
        }

        /// Everything but the lists.
        var states: [Feed.Event] { events.filter { $0 == .live || $0 == .lost } }

        func opened(on subscription: FakeRemoteSubscription? = nil) {
            (subscription ?? newest).send(.opened(DataOpened(service: "terminals", version: 1)))
        }

        func push(_ terminals: [TerminalInfo], revision: UInt64, on subscription: FakeRemoteSubscription? = nil) throws {
            (subscription ?? newest).send(.snapshot(seq: revision, json: try RemoteDataFixtures.json(encoding: Self.snapshot(terminals, revision))))
        }

        /// Until every list that came was decoded.
        func decoded() async {
            while let decoding = feed.decoding { await awaitTaskBounded(decoding) }
        }

        /// Live with t1, revision 1.
        func start() async throws {
            opened()
            try push([terminal("t1")], revision: 1)
            await decoded()
            try #require(feed.isLive)
            events = []
        }

        static func snapshot(_ terminals: [TerminalInfo], _ revision: UInt64) -> TerminalsSnapshot {
            TerminalsSnapshot(terminals: terminals, asOf: Date(timeIntervalSince1970: 1_800_000_000), revision: revision)
        }

        static func answer(_ terminals: [TerminalInfo], _ revision: UInt64) throws -> Result<JSONValue, RemoteTerminalError> {
            .success(try JSONValue(encoding: snapshot(terminals, revision)))
        }
    }

    private static func terminal(_ id: String, title: String = "zsh", at time: TimeInterval = 0, attention: AttentionLevel = .none) -> TerminalInfo {
        TerminalInfo(id: id, title: title, createdAt: Date(timeIntervalSince1970: 0), lastOutputAt: Date(timeIntervalSince1970: time), columns: 80, rows: 24,
                     attention: TerminalAttention(level: attention))
    }

    // MARK: - Which list counts

    @Test func theFirstListMakesItLive() async throws {
        let f = Fixture()
        f.opened()
        #expect(!f.feed.isLive && f.events.isEmpty, "a server that opens but can't send its list has to be asked")
        try f.push([Self.terminal("t1")], revision: 4)
        await f.decoded()
        #expect(f.events.first == .live && f.lists.map(\.ids) == [["t1"]] && f.feed.isLive)
        #expect(f.lists.first?.onlyActivity == false)
        #expect(f.clock.pendingCount == 0)
    }

    @Test func anOlderRevisionIsDropped() async throws {
        let f = Fixture()
        f.opened()
        try f.push([Self.terminal("t1")], revision: 5)
        await f.decoded()
        for revision: UInt64 in [4, 5] {
            try f.push([], revision: revision)
            await f.decoded()
        }
        try f.push([Self.terminal("t2")], revision: 6)
        await f.decoded()
        #expect(f.lists.map(\.ids) == [["t1"], ["t2"]])
    }

    /// A server that restarted counts from 1 again.
    @Test func aNewConnectionStartsOver() async throws {
        let f = Fixture()
        f.opened()
        try f.push([Self.terminal("t1")], revision: 50)
        await f.decoded()
        let error = RemoteDataFixtures.error(.serverBusy)
        f.newest.send(.interrupted(error, attempt: 1, retrying: true))
        #expect(!f.feed.isLive && f.states == [.live, .lost])
        f.newest.send(.interrupted(error, attempt: 2, retrying: true))
        #expect(f.states == [.live, .lost], "lost once")
        f.opened()
        try f.push([Self.terminal("t2")], revision: 1)
        await f.decoded()
        #expect(f.states == [.live, .lost, .live] && f.lists.map(\.ids) == [["t1"], ["t2"]])
        #expect(f.lists.last?.onlyActivity == false)
        // New rights: the connection changes without a word about the last one.
        f.opened()
        #expect(f.states.last == .lost && !f.feed.isLive)
        try f.push([], revision: 1)
        await f.decoded()
        #expect(f.states.last == .live && f.lists.last?.ids == [])
        let orders = f.events.compactMap { if case .list(let list, _) = $0 { list.order } else { nil } }
        #expect(orders == orders.sorted() && Set(orders.map(\.connection)).count == 3)
    }

    @Test func aListOfALostConnectionIsNotTaken() async throws {
        let f = Fixture()
        try await f.start()
        try f.push([], revision: 9)
        f.newest.send(.interrupted(RemoteDataFixtures.error(.serverBusy), attempt: 1, retrying: true))
        await f.decoded()
        #expect(f.lists.isEmpty && f.events == [.lost])
    }

    /// Of those that come while one is decoded, only the newest counts.
    @Test func ofManyListsTheNewestCounts() async throws {
        let f = Fixture()
        try await f.start()
        for revision: UInt64 in 2...40 { try f.push([Self.terminal("t\(revision)")], revision: revision) }
        await f.decoded()
        #expect(f.lists.map(\.ids) == [["t2"], ["t40"]])
    }

    @Test func brokenJSONIsLeftOut() async throws {
        let f = Fixture()
        try await f.start()
        f.newest.send(.snapshot(seq: 2, json: Data("{\"terminals\":7}".utf8)))
        await f.decoded()
        #expect(f.events == [.lost], "the server has to be asked until a list can be read")
        try f.push([Self.terminal("t2")], revision: 3)
        await f.decoded()
        #expect(f.states == [.lost, .live] && f.lists.map(\.ids) == [["t2"]])
    }

    // MARK: - What is new in it

    @Test func titlesAndTimesAloneAreOnlyActivity() async throws {
        let f = Fixture()
        try await f.start()
        try f.push([Self.terminal("t1", title: "✳ building", at: 60)], revision: 2)
        await f.decoded()
        try f.push([Self.terminal("t1", title: "✳ testing", at: 70)], revision: 3)
        await f.decoded()
        var working = Self.terminal("t1", title: "✳ testing", at: 70)
        working.foregroundPid = 77
        working.status = TerminalStatus(schema: RemoteAgentStatus.schema, body: #"{"state":"busy"}"#)
        try f.push([working], revision: 4)
        await f.decoded()
        #expect(f.lists.map(\.onlyActivity) == [true, true, true])
    }

    @Test func anAttentionIsNot() async throws {
        let f = Fixture()
        try await f.start()
        try f.push([Self.terminal("t1", title: "?", at: 60, attention: .question)], revision: 2)
        await f.decoded()
        try f.push([Self.terminal("t1", at: 61, attention: .question)], revision: 3)
        await f.decoded()
        try f.push([Self.terminal("t1", at: 61, attention: .question), Self.terminal("t2")], revision: 4)
        await f.decoded()
        #expect(f.lists.map(\.onlyActivity) == [false, true, false])
    }

    // MARK: - Read

    @Test func aListDuringAReadWaitsAndThenCounts() async throws {
        let f = Fixture()
        try await f.start()
        let read = Task { await f.feed.read() }
        try #require(await f.newest.waitForHeldRequests(1))
        #expect(f.newest.requests == [DataRequest(name: "read")])
        try f.push([Self.terminal("t3")], revision: 3)
        #expect(f.feed.decoding == nil && f.events.isEmpty && f.feed.isReading)
        f.newest.answerHeld(at: 0, with: try Fixture.answer([Self.terminal("t2")], 2))
        #expect(await read.value?.terminals.map(\.id) == ["t2"])
        await f.decoded()
        #expect(f.lists.map(\.ids) == [["t3"]] && !f.feed.isReading)
        #expect(f.clock.pendingCount == 0)
    }

    /// The user forgot t1. A list from before says that it is there.
    @Test func aStaleListAfterAForgetNeverShows() async throws {
        let f = Fixture()
        try await f.start()
        // Before the read, during it and after its answer.
        try f.push([Self.terminal("t1", at: 2)], revision: 2)
        let read = Task { await f.feed.read() }
        try #require(await f.newest.waitForHeldRequests(1))
        try f.push([Self.terminal("t1", at: 3)], revision: 3)
        f.newest.answerHeld(at: 0, with: try Fixture.answer([], 5))
        #expect(await read.value?.terminals == [])
        await f.decoded()
        try f.push([Self.terminal("t1", at: 4)], revision: 4)
        await f.decoded()
        #expect(f.events.isEmpty)
    }

    /// Compared with the last list, not with the one from when it was decoded first.
    @Test func whatIsNewIsToldAfterTheRead() async throws {
        let f = Fixture()
        try await f.start()
        let read = Task { await f.feed.read() }
        try #require(await f.newest.waitForHeldRequests(1))
        try f.push([Self.terminal("t1", at: 9)], revision: 3)
        f.newest.answerHeld(at: 0, with: try Fixture.answer([Self.terminal("t1", attention: .question)], 2))
        _ = await read.value
        await f.decoded()
        #expect(f.lists.map(\.onlyActivity) == [false], "the question is gone")
    }

    @Test func twoChangesShareOneRead() async throws {
        let f = Fixture()
        try await f.start()
        let first = Task { await f.feed.read() }, second = Task { await f.feed.read() }
        try #require(await f.newest.waitForHeldRequests(1))
        // What happens now can be missing in the answer to the one that was sent.
        let third = Task { await f.feed.read() }, fourth = Task { await f.feed.read() }
        f.newest.answerHeld(at: 0, with: try Fixture.answer([], 2))
        #expect(await first.value?.order.revision == 2)
        #expect(await second.value?.order.revision == 2)
        try #require(await f.newest.waitForHeldRequests(2))
        #expect(f.feed.isReading)
        f.newest.answerHeld(at: 1, with: try Fixture.answer([Self.terminal("t9")], 3))
        #expect(await third.value?.order.revision == 3)
        #expect(await fourth.value?.order.revision == 3)
        #expect(f.newest.requests.count == 2 && !f.feed.isReading)
    }

    @Test func aReadWithoutAnswerGivesUpAfterTenSeconds() async throws {
        let f = Fixture()
        try await f.start()
        let old = f.newest
        let read = Task { await f.feed.read() }
        try #require(await old.waitForHeldRequests(1))
        try #require(await f.clock.waitForSleepers(1))
        #expect(await f.clock.advance(by: .seconds(9)) == 0)
        #expect(await f.clock.advance(by: .seconds(1)) == 1)
        #expect(await read.value == nil)
        // What was pushed meanwhile can be older than the change, so all starts over.
        #expect(old.cancelCount == 1 && f.data.subscribes.count == 2 && f.events == [.lost] && !f.feed.isLive)
        f.opened()
        try f.push([], revision: 7)
        await f.decoded()
        #expect(f.states == [.lost, .live])
        old.answerHeld(at: 0, with: .failure(RemoteDataFixtures.error(.timedOut)))
    }

    @Test func aRefusedReadStartsOver() async throws {
        let f = Fixture()
        try await f.start()
        let old = f.newest
        let read = Task { await f.feed.read() }
        try #require(await old.waitForHeldRequests(1))
        old.answerHeld(at: 0, with: .failure(RemoteDataFixtures.error(.serverBusy)))
        #expect(await read.value == nil)
        #expect(old.cancelCount == 1 && f.data.subscribes.count == 2 && f.events == [.lost])
        try #require(!f.feed.isLive)
        #expect(await f.feed.read() == nil, "until a list came again")
        #expect(f.newest.requests.isEmpty)
    }

    /// The new connection's first list is newer than the change.
    @Test func aReadOverADropIsNotAnswered() async throws {
        let f = Fixture()
        try await f.start()
        let read = Task { await f.feed.read() }
        try #require(await f.newest.waitForHeldRequests(1))
        f.newest.send(.interrupted(RemoteDataFixtures.error(.serverBusy), attempt: 1, retrying: true))
        f.opened()
        try f.push([Self.terminal("t2")], revision: 1)
        f.newest.answerHeld(at: 0, with: try Fixture.answer([Self.terminal("t1")], 90))
        #expect(await read.value == nil)
        await f.decoded()
        #expect(f.data.subscribes.count == 1 && f.states == [.lost, .live] && f.lists.map(\.ids) == [["t2"]])
    }

    // MARK: - Open and closed

    @Test func openAndClosedAskForTheirIntervals() throws {
        for (mode, interval, activity) in [(Feed.Mode.open, 2.0, 15.0), (.closed, 10, 300)] {
            let f = Fixture(mode)
            let open = f.data.subscribes[0].open
            #expect((open.service, open.version, open.topic) == ("terminals", 1, "list"))
            let params = try open.params?.decode(TerminalsListParams.self)
            #expect(params == TerminalsListParams(interval: interval, activityInterval: activity))
        }
    }

    @Test func changingModeOpensBeforeItCancels() async throws {
        let f = Fixture()
        try await f.start()
        let closed = f.newest
        f.feed.setMode(.open)
        f.feed.setMode(.open)
        let open = f.newest
        #expect(f.data.subscribes.count == 2 && closed.cancelCount == 0)
        f.opened(on: open)
        try f.push([Self.terminal("t2")], revision: 2, on: closed)
        await f.decoded()
        #expect(f.lists.map(\.ids) == [["t2"]] && f.feed.isLive && closed.cancelCount == 0)
        try f.push([Self.terminal("t3")], revision: 3, on: open)
        #expect(closed.cancelCount == 1)
        await f.decoded()
        #expect(f.lists.map(\.ids) == [["t2"], ["t3"]] && f.states.isEmpty)
        // And back before the new one said anything.
        f.feed.setMode(.closed)
        let unused = f.newest
        f.feed.setMode(.open)
        #expect(unused.cancelCount == 1 && open.cancelCount == 0 && f.data.subscribes.count == 3 && f.feed.isLive)
    }

    /// Its revisions go on: a list of the new one from before a read is still older.
    @Test func aStaleFirstListOfTheOtherModeIsDropped() async throws {
        let f = Fixture()
        try await f.start()
        let closed = f.newest
        f.feed.setMode(.open)
        let open = f.newest
        f.opened(on: open)
        let read = Task { await f.feed.read() }
        try #require(await closed.waitForHeldRequests(1))
        try f.push([Self.terminal("t1")], revision: 2, on: open)
        #expect(closed.cancelCount == 0, "its read still waits")
        closed.answerHeld(at: 0, with: try Fixture.answer([], 3))
        #expect(await read.value?.terminals == [])
        await f.decoded()
        #expect(closed.cancelCount == 1 && f.events.isEmpty && f.feed.isLive)
        #expect(f.data.subscribes.count == 2)
    }

    @Test func aDropWhileTheModeChangesLeavesOne() async throws {
        let f = Fixture()
        try await f.start()
        let closed = f.newest
        f.feed.setMode(.open)
        let open = f.newest
        let error = RemoteDataFixtures.error(.serverBusy)
        open.send(.interrupted(error, attempt: 1, retrying: true))
        #expect(f.feed.isLive, "the server can refuse the new one alone, for now")
        closed.send(.interrupted(error, attempt: 1, retrying: true))
        #expect(closed.cancelCount == 1 && open.cancelCount == 0 && f.events == [.lost])
        f.opened(on: open)
        try f.push([Self.terminal("t2")], revision: 1, on: open)
        await f.decoded()
        #expect(f.states == [.lost, .live])
    }

    @Test func beforeItIsLiveTheModeReplacesIt() {
        let f = Fixture()
        let closed = f.newest
        f.feed.setMode(.open)
        #expect(closed.cancelCount == 1 && f.newest.cancelCount == 0 && f.data.subscribes.count == 2)
    }

    // MARK: - Refused, ended, paused

    @Test func endedIsTriedAgainAfterTenMinutes() async throws {
        let f = Fixture()
        try await f.start()
        f.newest.send(.ended(RemoteDataFixtures.error(.serverError)))
        #expect(f.events == [.lost] && f.feed.isEnded && !f.feed.isLive)
        f.feed.setMode(.open)
        f.feed.retryIfDue()
        await f.clock.advance(by: .seconds(599))
        f.feed.retryIfDue()
        #expect(f.data.subscribes.count == 1)
        await f.clock.advance(by: .seconds(1))
        f.feed.retryIfDue()
        #expect(f.data.subscribes.count == 2 && f.data.subscribes[1].open == Feed.Mode.open.dataOpen && !f.feed.isEnded)
        // As with a list that is too large: it opens, and ends without one.
        f.opened()
        f.newest.send(.ended(RemoteDataFixtures.error(.serverError)))
        f.feed.retryIfDue()
        #expect(f.data.subscribes.count == 2 && f.events == [.lost])
    }

    @Test func withoutPermissionItWaitsForTheGrant() async throws {
        let f = Fixture()
        f.newest.send(.notPermitted(RemoteDataFixtures.error(.serverError)))
        #expect(f.events.isEmpty && !f.feed.isLive && !f.feed.isEnded && f.newest.cancelCount == 0)
        f.opened()
        try f.push([], revision: 1)
        await f.decoded()
        #expect(f.states == [.live])
    }

    @Test func pausedIsToldOnce() {
        let f = Fixture()
        f.feed.setPaused(true)
        f.feed.setPaused(true)
        #expect(f.newest.pausedValues == [true])
        f.feed.setMode(.open)
        #expect(f.data.subscribes.last?.paused == true)
        f.feed.setPaused(false)
        #expect(f.newest.pausedValues == [false])
    }

    @Test func nothingComesAfterCancel() async throws {
        let f = Fixture()
        try await f.start()
        try f.push([Self.terminal("t2")], revision: 2)
        let decoding = f.feed.decoding
        let read = Task { await f.feed.read() }
        try #require(await f.newest.waitForHeldRequests(1))
        f.feed.cancel()
        f.newest.answerHeld(at: 0, with: try Fixture.answer([], 3))
        #expect(await read.value == nil)
        await awaitTaskBounded(decoding)
        #expect(f.events.isEmpty && f.newest.cancelCount == 1 && f.data.subscribes.count == 1)
        f.feed.setMode(.open)
        await f.clock.advance(by: .seconds(600))
        f.feed.retryIfDue()
        #expect(f.data.subscribes.count == 1 && f.clock.pendingCount == 0)
    }

    @Test func withTheGateClosedThereIsNone() {
        let data = FakeRemoteData(gateOpen: false)
        #expect(Feed(server: RemoteDataFixtures.server, mode: .open, data: data, clock: TestClock()) { _ in } == nil)
        #expect(data.subscribes.isEmpty)
    }
}
