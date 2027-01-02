// RemoteTerminalPushTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import Testing

/// The Remote Terminals list from servers that push it (#1317).
@MainActor
struct RemoteTerminalPushTests {
    private typealias F = RemoteRegistryFixture
    private static let gordon = "aa11", joe = "bb22"

    /// Servers that say the same to `GET`, to `read` and in what they push.
    @MainActor
    private final class Servers {
        let f: RemoteRegistryFixture
        let data = FakeRemoteData()
        let registry: RemoteTerminalRegistry
        private var lists: [String: [TerminalInfo]] = [:]
        private var revision: UInt64 = 0
        /// The server's clock minus this Mac's.
        var clockOffset: TimeInterval = 0
        var readFails = false
        /// The servers of each refresh that is over.
        private var landed = AsyncMailbox<[String]>()
        var refreshed: [String] = [], listed: [String] = [], answered: [String] = []

        init(_ servers: [RemoteServerRef] = [F.gordon], pushing: Bool = true) {
            f = F(servers: servers)
            for server in servers {
                f.capabilities[server.pin] = [ServerCapability.terminalStatus] + (pushing ? [RemoteTerminalListFeed.capability] : [])
                f.device(pin: server.pin)
            }
            f.data = data
            registry = f.registry()
            data.onSubscribe = { [weak self] subscription in
                guard let self, let pin = data.subscribes.last?.server.pin else { return }
                subscription.respond = { [weak self] _ throws(RemoteTerminalError) in
                    guard let self, !readFails, let json = try? JSONValue(encoding: snapshot(pin)) else { throw RemoteDataFixtures.error(.serverBusy) }
                    return json
                }
            }
            registry.onRefreshed = { [weak self] in
                self?.refreshed += $0
                self?.landed.put($0)
            }
            registry.onListed = { [weak self] in self?.listed.append($0) }
            registry.onAnswered = { [weak self] in self?.answered.append($0) }
        }

        /// What is there from now on. Says nothing by itself.
        func set(_ list: [TerminalInfo], pin: String = gordon) {
            lists[pin] = list
            f.terminals(list, pin: pin)
        }

        func snapshot(_ pin: String) -> TerminalsSnapshot {
            revision += 1
            return TerminalsSnapshot(terminals: lists[pin] ?? [], asOf: f.now.addingTimeInterval(clockOffset), revision: revision)
        }

        func subscriptions(_ pin: String = gordon) -> [FakeRemoteSubscription] {
            zip(data.subscribes, data.subscriptions).filter { $0.0.server.pin == pin }.map(\.1)
        }

        func mode(_ pin: String = gordon) -> RemoteTerminalListFeed.Mode? {
            registry.feeds[pin]?.mode
        }

        func opened(_ pin: String = gordon) {
            subscriptions(pin).last?.send(.opened(DataOpened(service: "terminals", version: 1)))
        }

        /// The server sends what is there, or `list`, and all that follows is over.
        func push(_ list: [TerminalInfo]? = nil, pin: String = gordon) async {
            if let list { set(list, pin: pin) }
            await send(snapshot(pin), pin: pin)
        }

        func send(_ snapshot: TerminalsSnapshot, pin: String = gordon) async {
            guard let json = try? RemoteDataFixtures.json(encoding: snapshot) else { return }
            subscriptions(pin).last?.send(.snapshot(seq: snapshot.revision, json: json))
            while let decoding = registry.feeds[pin]?.decoding { await awaitTaskBounded(decoding) }
            await awaitTaskBounded(registry.rightsTasks[pin])
        }

        func drop(_ pin: String = gordon) {
            subscriptions(pin).last?.send(.interrupted(RemoteDataFixtures.error(.serverBusy), attempt: 1, retrying: true))
        }

        /// Lists `list` as today, and is live if that is worth a feed.
        func start(_ list: [TerminalInfo]) async {
            set(list)
            await registry.refresh(pins: [gordon])
            guard registry.feeds[gordon] != nil else { return }
            opened()
            await push()
            forgetCounts()
        }

        func forgetCounts() { (refreshed, listed, answered, asked) = ([], [], [], f.calls.calls.count) }
        private var asked = 0

        /// The kinds of requests since `start`.
        var requests: [String] { f.calls.calls.dropFirst(asked).map(\.kind) }

        /// The minute's timer comes round, and no live server is asked again: the limit of a `read`
        /// waits on the clock too, so this would return before the answer, and the next minute
        /// would end the `read`. Then use `minuteThatAsks`.
        func minute() async -> Bool {
            guard await f.clock.waitForSleepers(1) else { return false }
            f.now += 60
            await f.clock.advance(by: .seconds(60))
            return await f.clock.waitForSleepers(1)
        }

        /// The same for one that asks the server again.
        func minuteThatAsks() async -> Bool {
            guard await f.clock.waitForSleepers(1) else { return false }
            landed = AsyncMailbox()
            f.now += 60
            await f.clock.advance(by: .seconds(60))
            return await landed.next() != nil
        }

        func openTab(_ id: String, pin: String = gordon) {
            f.openTabs.append(OpenRemoteTab(pin: pin, terminalID: id, tabID: UUID(), isController: true))
        }

        /// Shows the list, and returns once every server was asked or read.
        func openList() async -> Task<Void, Never> {
            var missing = Set(f.servers.map(\.pin))
            landed = AsyncMailbox()
            let task = Task { await registry.refreshWhileOpen() }
            while !missing.isEmpty, let pins = await landed.next() { missing.subtract(pins) }
            return task
        }

        func tearDown() {
            registry.stop()
            f.tearDown()
        }

        /// Whether a view that shows anything of the registry would be drawn again.
        func publishes(_ body: () async -> Void) async -> Bool {
            let changed = HeldRequestProgress()
            withObservationTracking {
                _ = (registry.snapshots, registry.own, registry.endErrors, registry.dropped)
            } onChange: { changed.set(1) }
            await body()
            return changed.value == 1
        }
    }

    /// Started from one of this Mac's terminals, by a coordinator.
    private static func agent(_ id: String = "a1", title: String = "claude", at time: TimeInterval = 0, asks: Bool = false,
                              state: TerminalState = .running) -> TerminalInfo {
        var terminal = F.terminal(id, client: "dumont", state: state, labels: [RemoteNamedAgent.label: id], parent: "t9")
        terminal.purpose = .agent
        terminal.title = title
        terminal.lastOutputAt = Date(timeIntervalSince1970: 1_800_000_000 + time)
        terminal.attention = TerminalAttention(level: asks ? .question : .none)
        return terminal
    }

    // MARK: - Where it subscribes

    @Test func closedWithAnAgentItSubscribes() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        #expect(s.data.subscribes.count == 1 && s.mode() == .closed && s.registry.feeds[Self.gordon]?.isLive == true)
        await s.push([Self.agent(state: .exited(code: 0))])
        #expect(s.registry.feeds.isEmpty && s.subscriptions()[0].cancelCount == 1, "nothing is left that may ask")
    }

    @Test func closedWithATabItSubscribes() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([F.terminal("t1")])
        #expect(s.data.subscribes.isEmpty)
        s.openTab("t1")
        s.registry.startPollIfNeeded()
        #expect(s.data.subscribes.count == 1 && s.mode() == .closed)
        s.f.openTabs = []
        s.registry.startPollIfNeeded()
        #expect(s.registry.feeds.isEmpty)
    }

    @Test func closedWithOnlyAnOwnTerminalItAsksEachMinute() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([F.terminal("t1")])
        #expect(s.data.subscribes.isEmpty && s.registry.pollablePins() == [Self.gordon] && s.registry.pollTask != nil)
    }

    @Test func aServerWithNothingOfOursGetsNothing() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([F.terminal("o1", mine: false)])
        #expect(s.data.subscribes.isEmpty && s.registry.pollTask == nil)
    }

    @Test func openItSubscribesToEveryServer() async {
        let s = Servers([F.gordon, F.joe])
        defer { s.tearDown() }
        s.set([])
        s.set([], pin: Self.joe)
        let open = await s.openList()
        #expect(Set(s.registry.feeds.keys) == [Self.gordon, Self.joe] && s.mode() == .open && s.mode(Self.joe) == .open)
        open.cancel()
        #expect(await awaitTaskBounded(open))
        #expect(s.registry.feeds.isEmpty && s.data.subscriptions.allSatisfy { $0.cancelCount == 1 })
    }

    @Test func twoOpenListsShareOneFeed() async {
        let s = Servers()
        defer { s.tearDown() }
        s.set([])
        let first = await s.openList()
        let second = Task { await s.registry.refreshWhileOpen() }
        #expect(await s.f.clock.waitForSleepers(2))
        #expect(s.data.subscribes.count == 1)
        first.cancel()
        #expect(await awaitTaskBounded(first))
        #expect(s.mode() == .open)
        second.cancel()
        #expect(await awaitTaskBounded(second))
        #expect(s.registry.feeds.isEmpty)
    }

    // MARK: - What it saves, and what it brings

    @Test func aLiveServerIsNeverAskedForItsList() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        let lastSeen = s.registry.snapshots[Self.gordon]?.lastSeen
        #expect(await s.minute())
        #expect(await s.minute())
        #expect(s.requests.isEmpty)
        #expect(s.registry.snapshots[Self.gordon]?.lastSeen != lastSeen, "it is there")
        #expect(s.refreshed == [Self.gordon, Self.gordon] && s.answered == [Self.gordon, Self.gordon], "what goes by the minute goes on")
        s.registry.noteChanged(pin: Self.gordon)
        await awaitTaskBounded(s.registry.eventTask)
        #expect(s.requests == ["device"] && s.subscriptions()[0].requests == [DataRequest(name: "read")])
        let open = await s.openList()
        #expect(s.requests == ["device", "device"])
        open.cancel()
        #expect(await awaitTaskBounded(open))
    }

    @Test func anAgentThatAsksColorsTheIconWithoutATick() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        #expect(s.registry.summary().tint == .plain)
        #expect(await s.publishes { await s.push([Self.agent(asks: true)]) })
        #expect(s.registry.summary().needsYou == 1 && s.registry.summary().tint == .accent)
        #expect(s.requests.isEmpty && s.listed == [Self.gordon])
    }

    @Test func itsAnswerTakesTheColorAway() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent(asks: true)])
        #expect(s.registry.summary().needsYou == 1)
        await s.push([Self.agent()])
        #expect(s.registry.summary().needsYou == 0 && s.registry.summary().tint == .plain)
    }

    @Test func titlesAloneChangeNothingWhileClosed() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        #expect(await !s.publishes { await s.push([Self.agent(title: "✳ building", at: 5)]) })
        #expect(await s.minute())
        #expect(s.registry.listed().first?.terminal.title == "✳ building", "the minute's timer passes it on")
        let open = await s.openList()
        s.opened()
        await s.push([Self.agent(title: "✳ testing", at: 9)])
        #expect(s.registry.listed().first?.terminal.title == "✳ testing", "while open at once")
        open.cancel()
        #expect(await awaitTaskBounded(open))
    }

    /// By counting: what a view reads, a write to disk and a request.
    @Test func twentyAgentsWithNewTitles() async {
        let s = Servers()
        defer { s.tearDown() }
        func agents(_ second: Int) -> [TerminalInfo] { (1...20).map { Self.agent("a\($0)", title: "✳ step \(second)", at: Double(second)) } }
        await s.start(agents(0))
        s.openTab("a1")
        let saved = s.f.defaults.data(forKey: SettingsPreference.remoteOwnTerminalsKey)
        let published = await s.publishes {
            for second in 1...60 { await s.push(agents(second)) }
        }
        #expect(!published)
        #expect(s.requests.isEmpty && s.subscriptions()[0].requests.isEmpty)
        #expect(s.refreshed.isEmpty && s.listed.isEmpty && s.answered.isEmpty)
        #expect(s.f.defaults.data(forKey: SettingsPreference.remoteOwnTerminalsKey) == saved)
    }

    // MARK: - Older servers

    @Test func anOlderServerIsAskedAsBefore() async {
        let s = Servers(pushing: false)
        defer { s.tearDown() }
        await s.start([Self.agent()])
        let before = s.f.terminalCalls()
        #expect(await s.minute())
        #expect(s.data.subscribes.isEmpty && s.f.terminalCalls() == before + 1)
        #expect(!s.f.calls.calls.contains { $0.kind == "info" }, "not with every minute")
    }

    @Test func anUpdatedServerIsNoticedWhenTheListOpens() async {
        let s = Servers(pushing: false)
        defer { s.tearDown() }
        await s.start([Self.agent()])
        let info = ServerInfo(name: "gordon", serverVersion: "0.4.5", keyHash: Self.gordon, capabilities: [RemoteTerminalListFeed.capability])
        func open() async {
            let open = await s.openList()
            await awaitTaskBounded(s.registry.infoTasks[Self.gordon])
            open.cancel()
            #expect(await awaitTaskBounded(open))
        }
        var old = info
        old.capabilities = []
        s.f.calls.answer("info", pin: Self.gordon, with: .success(.info(old)))
        await open()
        s.f.calls.answer("info", pin: Self.gordon, with: .success(.info(info)))
        await open()
        #expect(s.data.subscribes.isEmpty && s.f.calls.calls.filter { $0.kind == "info" }.count == 1, "at most every ten minutes")
        s.f.clock.setWallClock(s.f.clock.now.addingTimeInterval(600))
        await open()
        #expect(!s.data.subscribes.isEmpty && s.mode() == .closed)
    }

    /// It pushed its list before, too, and what it lacks is something else.
    @Test(arguments: [true, false])
    func aServerUpdatedToMoreIsNoticedWhenItReconnects(isWanted: Bool) async {
        let s = Servers()
        defer { s.tearDown() }
        let new = [RemoteTerminalListFeed.capability, "prompts/1"]
        await s.start([Self.agent(asks: true)])
        #expect(s.subscriptions().count == 1, "precondition")
        s.registry.wantsInfo = { [f = s.f] pin in isWanted && f.capabilities[pin]?.contains("prompts/1") != true }
        var isTold = false
        s.registry.onPinsChecked = { [f = s.f] in
            if f.capabilities[Self.gordon]?.contains("prompts/1") == true { isTold = true }
        }
        s.f.calls.answer("info", pin: Self.gordon, with: .success(.info(ServerInfo(name: "gordon", serverVersion: "0.5.0", keyHash: Self.gordon, capabilities: new))))
        for _ in 0..<2 {
            s.drop()
            s.opened()
            await s.push()
            await awaitTaskBounded(s.registry.infoTasks[Self.gordon])
            #expect(isTold == isWanted)
        }
        #expect(s.requests.filter { $0 == "info" }.count == (isWanted ? 1 : 0), "once it has all, never again")
    }

    /// Its connection comes and goes, and it never offers what is wanted or doesn't even answer.
    @Test(arguments: [true, false])
    func aFlappingServerIsAskedOnceAMinute(answers: Bool) async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent(asks: true)])
        if answers {
            s.f.calls.answer("info", pin: Self.gordon, with: .success(.info(ServerInfo(
                name: "gordon", serverVersion: "0.4.5", keyHash: Self.gordon, capabilities: [RemoteTerminalListFeed.capability]))))
        }
        s.registry.wantsInfo = { _ in true }
        func flap() async {
            for _ in 0..<5 {
                s.drop()
                s.opened()
                await s.push()
                await awaitTaskBounded(s.registry.infoTasks[Self.gordon])
            }
        }
        await flap()
        #expect(s.requests.filter { $0 == "info" }.count == 1)
        #expect(await s.minute())
        await flap()
        #expect(s.requests.filter { $0 == "info" }.count == 2)
    }

    /// Nobody wants more of it, so a reconnect asks nothing that it didn't ask before.
    @Test func aReconnectAloneIsNoReasonToAskForCapabilities() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent(asks: true)])
        s.f.capabilities[Self.gordon] = []
        s.drop()
        s.opened()
        await s.push()
        #expect(s.registry.infoTasks.isEmpty && !s.requests.contains("info"))
    }

    /// Paired by another program, so the list of paired servers doesn't say what it offers.
    @Test func aServerWithUnknownCapabilitiesIsAskedOnceItHasATab() async {
        let s = Servers(pushing: false)
        defer { s.tearDown() }
        s.f.capabilities[Self.gordon] = nil
        s.f.calls.answer("info", pin: Self.gordon, with: .failure(.noAddress(pin: Self.gordon)))
        s.registry.wantsInfo = { _ in false }
        await s.start([Self.agent()])
        s.registry.startPollIfNeeded()
        #expect(s.registry.infoTasks.isEmpty && !s.requests.contains("info"))

        s.registry.wantsInfo = { _ in true }
        s.registry.startPollIfNeeded()
        await awaitTaskBounded(s.registry.infoTasks[Self.gordon])
        s.registry.startPollIfNeeded()
        #expect(s.requests.filter { $0 == "info" }.count == 1 && s.registry.infoTasks.isEmpty)

        // No answer: the next minute asks again, and then it is known.
        s.f.calls.answer("info", pin: Self.gordon, with: .success(.info(ServerInfo(
            name: "gordon", serverVersion: "0.4.5", keyHash: Self.gordon, capabilities: [RemotePromptAlerts.capability]))))
        var checks = 0
        s.registry.onPinsChecked = { checks += 1 }
        #expect(await s.minute())
        await awaitTaskBounded(s.registry.infoTasks[Self.gordon])
        #expect(s.f.capabilities[Self.gordon] == [RemotePromptAlerts.capability] && checks > 0)
        #expect(await s.minute())
        #expect(s.requests.filter { $0 == "info" }.count == 2)
    }

    @Test func aServerPairedAgainIsAskedAtOnce() async {
        let s = Servers(pushing: false)
        defer { s.tearDown() }
        s.f.capabilities[Self.gordon] = nil
        s.f.calls.answer("info", pin: Self.gordon, with: .success(.info(ServerInfo(
            name: "gordon", serverVersion: "0.4.5", keyHash: Self.gordon, capabilities: [RemotePromptAlerts.capability]))))
        s.registry.wantsInfo = { [f = s.f] pin in f.capabilities[pin] == nil }
        await s.start([Self.agent()])
        s.registry.startPollIfNeeded()
        await awaitTaskBounded(s.registry.infoTasks[Self.gordon])
        #expect(s.f.capabilities[Self.gordon] != nil, "precondition")

        let paired = s.f.servers
        s.f.servers = []
        s.f.capabilities[Self.gordon] = nil
        s.registry.start()
        s.f.servers = paired
        s.registry.startPollIfNeeded()
        await awaitTaskBounded(s.registry.infoTasks[Self.gordon])
        #expect(s.f.capabilities[Self.gordon] == [RemotePromptAlerts.capability])
        #expect(s.requests.filter { $0 == "info" }.count == 2)
    }

    @Test func anUpdatedServerIsNoticedWhenItComesBack() async {
        let s = Servers(pushing: false)
        defer { s.tearDown() }
        await s.start([Self.agent()])
        s.f.calls.answer("terminals", pin: Self.gordon, with: .failure(.noAddress(pin: Self.gordon)))
        #expect(await s.minute())
        #expect(s.registry.infoTasks.isEmpty)
        s.f.calls.answer("info", pin: Self.gordon, with: .success(.info(ServerInfo(
            name: "gordon", serverVersion: "0.4.5", keyHash: Self.gordon, capabilities: [RemoteTerminalListFeed.capability]))))
        s.set([Self.agent()])
        #expect(await s.minute())
        await awaitTaskBounded(s.registry.infoTasks[Self.gordon])
        #expect(s.data.subscribes.count == 1)
    }

    @Test func endedFailedGoesBackToAsking() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        s.subscriptions()[0].send(.ended(RemoteDataFixtures.error(.serverError)))
        #expect(await s.f.clock.waitForSleepers(2))
        let back = s.registry.returnTasks[Self.gordon]
        s.set([Self.agent(asks: true)])
        await s.f.clock.advance(by: .seconds(10))
        await awaitTaskBounded(back)
        #expect(s.requests.filter { $0 == "terminals" }.count == 1 && s.registry.summary().needsYou == 1)
        for _ in 0..<9 { #expect(await s.minute()) }
        #expect(s.requests.filter { $0 == "terminals" }.count == 10 && s.data.subscribes.count == 1)
        #expect(await s.minute())
        #expect(s.data.subscribes.count == 2, "after ten minutes it is tried again")
    }

    // MARK: - Which list counts

    @Test func aGetThatComesLateIsDropped() async throws {
        let s = Servers()
        defer { s.tearDown() }
        s.set([Self.agent()])
        s.openTab("a1")
        let held = HeldListCalls(s.f.calls)
        s.f.heldCalls = held
        // Subscribes and asks.
        s.registry.start()
        try #require(await held.asked.next() != nil)
        s.opened()
        await s.push([Self.agent(asks: true)])
        s.set([])
        held.release.put(true)
        #expect(await awaitTaskBounded(s.registry.launchTask))
        #expect(s.registry.summary().needsYou == 1)
        #expect(s.registry.snapshots[Self.gordon]?.access != nil, "its answer about rights counts")
    }

    /// The user forgot a1. Neither a list from before nor one that waited brings it back.
    @Test func aForgottenOneNeverComesBack() async {
        let s = Servers()
        defer { s.tearDown() }
        s.openTab("a2")
        await s.start([Self.agent("a1", state: .exited(code: 0)), Self.agent("a2")])
        let before = s.snapshot(Self.gordon)
        s.set([Self.agent("a2")])
        s.registry.noteChanged(pin: Self.gordon)
        await awaitTaskBounded(s.registry.eventTask)
        #expect(s.registry.listed().map(\.terminal.id) == ["a2"])
        #expect(await !s.publishes { await s.send(before) })
        #expect(s.registry.listed().map(\.terminal.id) == ["a2"])
    }

    /// The answer to the list's `read` comes after the list closed. The one pushed
    /// meanwhile is older, and the server says nothing more.
    @Test func aListThatClosesDuringItsReadLosesNothing() async throws {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        let closed = s.subscriptions()[0]
        closed.holdsRequests = true
        let open = Task { await s.registry.refreshWhileOpen() }
        #expect(await closed.waitForHeldRequests(1))
        s.set([Self.agent(asks: true)])
        let pushed = s.snapshot(Self.gordon)
        closed.send(.snapshot(seq: pushed.revision, json: try RemoteDataFixtures.json(encoding: pushed)))
        open.cancel()
        closed.answerHeld(at: 0, with: .success(try JSONValue(encoding: s.snapshot(Self.gordon))))
        #expect(await awaitTaskBounded(open))
        while let decoding = s.registry.feeds[Self.gordon]?.decoding { await awaitTaskBounded(decoding) }
        #expect(s.registry.summary().needsYou == 1 && s.registry.feeds[Self.gordon]?.isLive == true)
    }

    /// The same while the feed is only being opened: its first list was read before the Forget.
    @Test func theFirstListCanBeOlderThanAChange() async {
        let s = Servers()
        defer { s.tearDown() }
        s.openTab("a2")
        s.set([Self.agent("a1", state: .exited(code: 0)), Self.agent("a2")])
        await s.registry.refresh(pins: [Self.gordon])
        s.opened()
        let before = s.snapshot(Self.gordon)
        s.set([Self.agent("a2")])
        s.registry.noteChanged(pin: Self.gordon)
        await awaitTaskBounded(s.registry.eventTask)
        #expect(s.registry.listed().map(\.terminal.id) == ["a2"])
        #expect(await !s.publishes { await s.send(before) })
        await awaitTaskBounded(s.registry.eventTask)
        #expect(s.registry.listed().map(\.terminal.id) == ["a2"] && s.subscriptions()[0].requests.count == 1)
        await s.push([Self.agent("a2"), Self.agent("a3")])
        #expect(Set(s.registry.listed().map(\.terminal.id)) == ["a2", "a3"])
    }

    @Test func aReadWithoutAnswerAsksTheServer() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        s.readFails = true
        s.set([Self.agent(), Self.agent("a2")])
        s.registry.noteChanged(pin: Self.gordon)
        await awaitTaskBounded(s.registry.eventTask)
        #expect(s.requests.filter { $0 == "terminals" }.count == 1 && s.registry.listed().count == 2)
        #expect(s.data.subscribes.count == 2 && s.subscriptions()[0].cancelCount == 1)
        #expect(s.registry.snapshots[Self.gordon]?.status == .connected)
    }

    // MARK: - Away and back

    @Test func aHandOffDoesNotFlicker() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent(asks: true)])
        s.f.calls.answer("terminals", pin: Self.gordon, with: .failure(.noAddress(pin: Self.gordon)))
        let summary = s.registry.summary()
        #expect(await !s.publishes {
            s.drop()
            _ = await s.f.clock.waitForSleepers(2)
            await s.f.clock.advance(by: .seconds(9))
            s.opened()
        })
        #expect(s.registry.summary() == summary && s.registry.listed().allSatisfy { !$0.isStale })
        await s.push([Self.agent(asks: true)])
        #expect(s.registry.returnTasks.isEmpty && !s.requests.contains("terminals"))
        #expect(s.registry.snapshots[Self.gordon]?.status == .connected)
    }

    @Test func aServerThatIsAwayIsNotReachableAndPaused() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        s.f.calls.answer("terminals", pin: Self.gordon, with: .failure(.noAddress(pin: Self.gordon)))
        s.drop()
        let back = s.registry.returnTasks[Self.gordon]
        #expect(await s.f.clock.waitForSleepers(2))
        await s.f.clock.advance(by: .seconds(10))
        await awaitTaskBounded(back)
        let lastSeen = s.registry.snapshots[Self.gordon]?.lastSeen
        #expect(s.registry.snapshots[Self.gordon]?.status == .unreachable(lastSeen: lastSeen))
        #expect(s.subscriptions()[0].pausedValues.isEmpty, "once: the network can come back in a moment")
        s.registry.startPollIfNeeded()
        #expect(await s.minute())
        #expect(s.subscriptions()[0].pausedValues == [true])
        // Its return resumes.
        s.set([Self.agent(asks: true)])
        #expect(await s.minute())
        #expect(s.subscriptions()[0].pausedValues == [true, false] && s.registry.summary().needsYou == 1)
        s.opened()
        await s.push()
        #expect(s.registry.feeds[Self.gordon]?.isLive == true)
    }

    /// Without a connection to the helper no question starts it, only a feed that waits does.
    @Test func withoutTheHelperTheFeedIsNotPaused() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        s.drop()
        s.f.calls.answer("terminals", pin: Self.gordon, with: .failure(.helperNotConnected))
        for _ in 0..<3 { await s.registry.refresh(pins: [Self.gordon]) }
        #expect(s.registry.listed().allSatisfy(\.isStale) && s.subscriptions()[0].pausedValues.isEmpty)
        s.f.calls.answer("terminals", pin: Self.gordon, with: .failure(.noAddress(pin: Self.gordon)))
        await s.registry.refresh(pins: [Self.gordon])
        #expect(s.subscriptions()[0].pausedValues == [true])
    }

    @Test func aWakeAsksAgain() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        s.set([Self.agent(asks: true)])
        s.registry.noteWake()
        await awaitTaskBounded(s.registry.eventTask)
        #expect(s.registry.summary().needsYou == 1)
        #expect(s.requests == ["device"] && s.refreshed == [Self.gordon] && s.answered == [Self.gordon])
        // The line is dead, and nobody has noticed yet.
        s.subscriptions()[0].holdsRequests = true
        s.f.calls.answer("terminals", pin: Self.gordon, with: .failure(.noAddress(pin: Self.gordon)))
        let seen = s.registry.snapshots[Self.gordon]?.lastSeen
        s.f.now += 3600
        s.registry.noteWake()
        #expect(await s.subscriptions()[0].waitForHeldRequests(1))
        #expect(await s.f.clock.waitForSleepers(2))
        await s.f.clock.advance(by: .seconds(10))
        await awaitTaskBounded(s.registry.eventTask)
        #expect(s.registry.snapshots[Self.gordon]?.status == .unreachable(lastSeen: seen))
    }

    /// One that is away doesn't hold up the list of one that is there.
    @Test func aServerThatIsAwayHoldsUpNoOther() async throws {
        let s = Servers([F.gordon, F.joe])
        defer { s.tearDown() }
        await s.start([Self.agent()])
        let held = HeldListCalls(s.f.calls, pin: Self.joe)
        s.f.heldCalls = held
        s.set([Self.agent(asks: true)])
        s.registry.onRefreshed = { [weak s] pins in
            s?.refreshed += pins
            if pins == [Self.gordon] { held.release.put(true) }
        }
        s.registry.noteWake()
        #expect(await awaitTaskBounded(s.registry.eventTask))
        #expect(s.refreshed == [Self.gordon, Self.joe] && s.registry.summary().needsYou == 1)
    }

    // MARK: - What a list doesn't say

    @Test func aGrantAsksForTheRights() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        s.f.device(["controlOwn", "controlOthers"])
        // It closes the connection, or tells nobody.
        s.opened()
        await s.push()
        #expect(s.requests == ["device"] && s.registry.snapshots[Self.gordon]?.access?.permissions.contains(.controlOthers) == true)
        s.f.device(["controlOwn"])
        for _ in 0..<9 { #expect(await s.minute()) }
        #expect(s.requests == ["device"])
        #expect(await s.minuteThatAsks())
        #expect(s.requests == ["device", "device"] && s.registry.snapshots[Self.gordon]?.access?.permissions.contains(.controlOthers) == false)
    }

    /// The line works, but the server never said that the agent asks.
    @Test func aChangeThatWasNeverPushedShowsWithinTenMinutes() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        s.set([Self.agent(asks: true)])
        for _ in 0..<9 { #expect(await s.minute()) }
        #expect(s.registry.summary().needsYou == 0 && s.subscriptions()[0].requests.isEmpty)
        #expect(await s.minuteThatAsks())
        #expect(s.registry.summary().needsYou == 1)
        #expect(s.subscriptions()[0].requests.count == 1 && !s.requests.contains("terminals"))
    }

    @Test func aDropTurnsOrangeAfterThirtySeconds() async throws {
        let s = Servers()
        defer { s.tearDown() }
        s.openTab("t1")
        await s.start([F.terminal("t1")])
        s.openTab("t2")
        s.f.openTabs.removeFirst()
        s.set([F.terminal("t1"), F.terminal("t2")])
        await s.push()
        #expect(s.registry.summary().tint == .plain && s.registry.summary().disconnected == 1)
        let wait = try #require(s.registry.dropTasks[Self.gordon])
        #expect(await s.f.clock.waitForSleepers(2))
        await s.f.clock.advance(by: .seconds(30))
        #expect(await awaitTaskBounded(wait))
        #expect(s.registry.summary().tint == .warning && !s.requests.contains("terminals"))
    }

    @Test func aLostTerminalIsAskedAboutBeforeItIsGone() async {
        let s = Servers()
        defer { s.tearDown() }
        s.openTab("t2")
        await s.start([F.terminal("t1"), F.terminal("t2")])
        s.f.calls.answer("terminalStatuses", pin: Self.gordon, with: .failure(.noAddress(pin: Self.gordon)))
        await s.push([F.terminal("t2")])
        await awaitTaskBounded(s.registry.missingTasks[Self.gordon])
        #expect(Set(s.registry.listed().map(\.terminal.id)) == ["t1", "t2"])
        // The server says nothing more: the timer asks again.
        for task in s.registry.dropTasks.values { task.cancel() }
        s.f.statuses([.unknown("t1")])
        #expect(await s.minute())
        await awaitTaskBounded(s.registry.missingTasks[Self.gordon])
        #expect(s.f.statusCalls().count == 2 && s.registry.listed().map(\.terminal.id) == ["t2"])
    }

    /// Its clock is an hour ahead.
    @Test func agesGoByTheServersClock() async {
        let s = Servers()
        defer { s.tearDown() }
        s.clockOffset = 3600
        s.openTab("a2")
        var ended = Self.agent("a1", at: 3000, state: .exited(code: 0))
        ended.endedAt = s.f.now.addingTimeInterval(3000)
        await s.start([ended, Self.agent("a2")])
        #expect(s.registry.listed().allSatisfy { $0.clockOffset == 3600 })
        // A second more or less is the way here, not the clock.
        s.clockOffset = 3599
        await s.push([ended, Self.agent("a2", asks: true)])
        #expect(s.registry.listed().allSatisfy { $0.clockOffset == 3600 })
    }

    @Test func anEndErrorGoesWithTheTimer() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        s.registry.noteEndFailed(pin: Self.gordon, message: "no")
        #expect(await s.minute())
        #expect(s.registry.endErrors.isEmpty && s.requests.isEmpty)
    }

    /// Only a list that was read long enough after it tells whether it made a terminal.
    @Test func aCreateWithoutAnAnswerIsSettledByARead() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        s.registry.noteCreateUnanswered(pin: Self.gordon)
        await awaitTaskBounded(s.registry.eventTask)
        #expect(await s.minuteThatAsks())
        #expect(s.subscriptions()[0].requests.count == 2)
        #expect(await s.minute())
        #expect(s.subscriptions()[0].requests.count == 2 && !s.requests.contains("terminals"))
    }

    // MARK: - The end

    @Test func closingTheGateEndsEverything() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        s.drop()
        s.f.gate = false
        s.registry.stop()
        #expect(s.registry.feeds.isEmpty && s.registry.returnTasks.isEmpty && s.subscriptions()[0].cancelCount == 1)
        #expect(s.f.clock.pendingCount == 0)
    }

    @Test func unpairingEndsItsFeed() async {
        let s = Servers()
        defer { s.tearDown() }
        await s.start([Self.agent()])
        s.f.servers = []
        s.registry.startPollIfNeeded()
        #expect(s.registry.feeds.isEmpty && s.subscriptions()[0].cancelCount == 1)
    }
}
