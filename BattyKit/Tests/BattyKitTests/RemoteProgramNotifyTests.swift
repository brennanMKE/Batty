// RemoteProgramNotifyTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `notify` from a program in a remote terminal, as the app handles it.
@MainActor
struct RemoteProgramNotifyTests {
    private static let server = RemoteServerRef(pin: "PIN-THIS", name: "cameron")
    private static let otherServer = RemoteServerRef(pin: "PIN-OTHER", name: "gordon")
    private let testDefaults = TestDefaults()
    private let clock = TestClock(now: Date(timeIntervalSince1970: 1_000_000))
    private let notifier = SpyBellNotifier()

    // MARK: - Fixture

    private func remoteTab(_ server: RemoteServerRef = Self.server, clock: (any SchedulingClock)? = nil) -> TabRuntime {
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: .controller),
                                 channel: FakeRemoteChannel(), clock: clock ?? self.clock)
        let tab = TabRuntime(hostBridgeFactory: .disabled, remote: spec)
        connect(tab, .live(.controller))
        return tab
    }

    private func connect(_ tab: TabRuntime, _ connection: RemoteConnectionState) {
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: connection))
    }

    private func localTab() -> TabRuntime {
        TabRuntime(workingDirectory: "/Users/me", hostBridgeFactory: .disabled)
    }

    private func session(_ tabs: [TabRuntime], title: String = "Mine") -> SessionRuntime {
        SessionRuntime(title: title, tree: SplitTree(root: .leaf(PaneRuntime(tabs: tabs))), titleOverride: true)
    }

    private func makeStore(_ sessions: [SessionRuntime], notifier: SpyBellNotifier? = nil) -> AppStateStore {
        let store = AppStateStore(
            sessions: sessions, notifier: notifier ?? self.notifier, preferences: testDefaults.defaults,
            projectsFileURL: URL(fileURLWithPath: testDefaults.suiteName + "-projects/projects.json"))
        store.isBattyActiveProvider = { false }
        store.nameSuggester = nil
        return store
    }

    private func notify(
        _ store: AppStateStore, _ tab: TabRuntime, title: String = "Tests passed", body: String? = nil, sound: Bool? = nil,
        target: UUID? = nil, policy: RemoteProgramRequestPolicy = .allow
    ) throws -> ChannelAnswer? {
        var args: [String: ChannelJSON] = ["title": .string(title)]
        args["body"] = body.map { .string($0) }
        args["sound"] = sound.map { .bool($0) }
        args["tab"] = target.map { .string($0.uuidString) }
        let request = try ChannelRequest.validate(try ChannelRequest(verb: "notify", args: args).encoded())
        return try store.answerProgramRequest(.success(request), from: tab.id, policy: policy, mac: "Test MacBook").map { try ChannelAnswer.decode($0) }
    }

    private func reply(_ answer: ChannelAnswer?) throws -> NotifyReply {
        let answer = try #require(answer)
        #expect(answer.status == .ok)
        return try #require(answer.result(as: NotifyReply.self))
    }

    // MARK: - The row

    @Test func theRowIsOnTheRequestingTabWhileAnotherIsFocused() throws {
        let tab = remoteTab()
        let front = localTab()
        let pane = PaneRuntime(tabs: [front, tab])
        pane.activeTabID = front.id
        let mine = SessionRuntime(title: "Mine", tree: SplitTree(root: .leaf(pane)), titleOverride: true)
        let store = makeStore([mine])
        store.isBattyActiveProvider = { true }

        let same = try reply(notify(store, tab, title: "One"))
        #expect(same.result == .recorded)
        #expect((same.sessionID, same.paneID, same.tabID) == (mine.id, pane.id, tab.id))
        #expect(pane.activeTabID == front.id)
        #expect(mine.unseenBellCount == 1)

        let other = try #require(store.addSession(title: "Other"))
        store.windows[0].selectedSessionID = other.id
        #expect(try reply(notify(store, tab, title: "Two")).tabID == tab.id)
        #expect(store.windows[0].selectedSessionID == other.id)

        let far = remoteTab()
        let second = store.openWindowRuntime(for: WindowID())
        let farSession = second.addSession(title: "Far")
        farSession.tree.allPanes[0].tabs.append(far)
        second.selectedSessionID = second.sessions[0].id
        let selected = second.selectedSessionID
        #expect(try reply(notify(store, far, title: "Three")).sessionID == farSession.id)
        #expect(second.selectedSessionID == selected)
        #expect(store.windows[0].selectedSessionID == other.id)
        #expect(pane.activeTabID == front.id)

        let rows = store.bellFeed.entries.sorted { ($0.message ?? "") < ($1.message ?? "") }
        #expect(rows.map(\.message) == ["One", "Three", "Two"])
        #expect(rows.map(\.tabID) == [tab.id, far.id, tab.id])
        #expect(rows.allSatisfy { $0.source == .cli && !$0.seen })
        #expect(rows.first?.id == same.bellID)
    }

    @Test func itMatchesALocalNotify() throws {
        for (title, body, sound) in [("Tests passed", nil, false), ("Tests passed", "12 of 12", true)] as [(String, String?, Bool)] {
            let local = SpyBellNotifier()
            let remote = SpyBellNotifier()
            let localTab = remoteTab()
            let remoteTab = remoteTab()
            let localStore = makeStore([session([self.localTab(), localTab])], notifier: local)
            let remoteStore = makeStore([session([self.localTab(), remoteTab])], notifier: remote)

            let expected = try #require(localStore.recordCLINotification(tabID: localTab.id, title: title, body: body, playSound: sound).reply)
            let given = try reply(notify(remoteStore, remoteTab, title: title, body: body, sound: sound))
            #expect(given.result == expected.result && given.dropReason == expected.dropReason)
            #expect(given.bellID == remoteStore.bellFeed.entries.first?.id)

            let (row, other) = (try #require(localStore.bellFeed.entries.first), try #require(remoteStore.bellFeed.entries.first))
            #expect((row.message, row.seen, row.source) == (other.message, other.seen, other.source))
            #expect(remoteStore.bellFeed.entries.count == 1)
            #expect(remote.postedBanners == local.postedBanners)
            #expect(remote.postedBanners.count == 1)
            #expect(remote.postedPlaySoundFlags == local.postedPlaySoundFlags)
        }
    }

    @Test func aMutedSessionAndTheFocusedTabDropIt() throws {
        let tab = remoteTab()
        let mine = session([tab])
        let store = makeStore([mine])
        mine.notificationsMuted = true
        let muted = try reply(notify(store, tab))
        #expect((muted.result, muted.dropReason, muted.bellID) == (.dropped, .muted, nil))

        mine.notificationsMuted = false
        store.isBattyActiveProvider = { true }
        let focused = try reply(notify(store, tab))
        #expect((focused.result, focused.dropReason, focused.bellID) == (.dropped, .focused, nil))
        #expect(store.bellFeed.entries.isEmpty)
        #expect(notifier.postedEntries.isEmpty)
    }

    @Test func anUnreadRepeatCollapses() throws {
        let tab = remoteTab()
        let store = makeStore([session([localTab(), tab])])
        let first = try reply(notify(store, tab))
        let second = try reply(notify(store, tab))
        #expect(first.result == .recorded && second.result == .collapsed)
        #expect(first.bellID == second.bellID)
        #expect(store.bellFeed.entries.count == 1)
    }

    @Test func soundIsPassedOn() throws {
        let tab = remoteTab()
        let store = makeStore([session([localTab(), tab])])
        for (index, sound) in [nil, false, true].enumerated() { _ = try notify(store, tab, title: "\(index)", sound: sound) }
        #expect(notifier.postedPlaySoundFlags == [false, false, true])
    }

    // MARK: - Targets and policy

    @Test func aTabOfThisSessionIsAccepted() throws {
        let (tab, sibling) = (remoteTab(), remoteTab())
        let store = makeStore([session([localTab(), tab, sibling])])
        #expect(try reply(notify(store, tab, target: sibling.id)).tabID == sibling.id)
        #expect(try reply(notify(store, tab, title: "Own", target: tab.id)).tabID == tab.id)
        #expect(Set(store.bellFeed.entries.map(\.tabID)) == [tab.id, sibling.id])
    }

    @Test func otherTabsAreInvalid() throws {
        let (tab, local, elsewhere, far) = (remoteTab(), localTab(), remoteTab(Self.otherServer), remoteTab())
        let store = makeStore([session([tab, local, elsewhere]), session([far], title: "Other")])
        for id in [local.id, elsewhere.id, far.id, UUID()] {
            let answer = try #require(try notify(store, tab, target: id))
            #expect((answer.status, answer.field, answer.result) == (.invalid, "tab", nil))
        }
        #expect(store.bellFeed.entries.isEmpty)
        #expect(notifier.postedEntries.isEmpty)
        // A refused one doesn't count toward the limit.
        for index in 0..<5 { _ = try reply(notify(store, tab, title: "\(index)")) }
    }

    @Test func neverAndAWatchingTabAddNothing() throws {
        let tab = remoteTab()
        let store = makeStore([session([localTab(), tab])])
        #expect(try notify(store, tab, policy: .never)?.status == .off)
        connect(tab, .live(.observer))
        #expect(try notify(store, tab) == nil)
        #expect(store.bellFeed.entries.isEmpty)
        #expect(notifier.postedEntries.isEmpty)
    }

    // MARK: - The limit

    @Test func theLimitUsesTheClock() async throws {
        let (tab, sibling) = (remoteTab(), remoteTab())
        let mine = session([localTab(), tab, sibling])
        let store = makeStore([mine])
        func expectLimited(_ seconds: Int, target: UUID? = nil) throws {
            let rows = store.bellFeed.entries.count
            let answer = try #require(try notify(store, tab, title: UUID().uuidString, target: target))
            #expect(answer.status == .failed)
            #expect(answer.message == "too many notifications from this terminal; try again in \(seconds) s")
            #expect(answer.result == nil)
            #expect(store.bellFeed.entries.count == rows)
        }

        // One that is dropped counts too.
        mine.notificationsMuted = true
        #expect(try reply(notify(store, tab)).result == .dropped)
        mine.notificationsMuted = false
        await clock.advance(by: .milliseconds(2500))
        for index in 0..<4 { #expect(try reply(notify(store, tab, title: "\(index)")).result == .recorded) }
        try expectLimited(8)
        try expectLimited(8, target: sibling.id)
        #expect(try reply(notify(store, sibling, title: "sibling")).result == .recorded)

        connect(tab, .reconnecting(attempt: 1))
        connect(tab, .live(.controller))
        try expectLimited(8)

        await clock.advance(by: .milliseconds(7500))
        #expect(try reply(notify(store, tab, title: "first is out")).result == .recorded)
        try expectLimited(3)
    }

    /// A clock whose time the test sets, also back.
    private nonisolated final class SettableClock: SchedulingClock, @unchecked Sendable {
        var now: Date
        var uptime: Duration { .zero }
        init(_ now: Date) { self.now = now }
        func sleep(for duration: Duration) async {}
        func sleepStrictly(for duration: Duration) async {}
    }

    @Test func aClockSetBackDoesNotBlock() throws {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let clock = SettableClock(start)
        let model = try #require(remoteTab(clock: clock).remote)
        for _ in 0..<5 { #expect(model.admitNotification() == nil) }
        #expect(model.admitNotification() == 10)
        clock.now = start.addingTimeInterval(-86_400)
        #expect(model.admitNotification() == nil)
    }

    @Test func anOpenQuestionDoesNotBlockIt() throws {
        let tab = remoteTab()
        defer { TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id) }
        let mine = session([localTab(), tab])
        let store = makeStore([mine])
        func receive(_ verb: ChannelVerb, _ args: [String: ChannelJSON]) throws -> ChannelAnswer? {
            let request = try ChannelRequest.validate(try ChannelRequest(verb: verb.rawValue, args: args).encoded())
            var sent: Data?
            store.receiveProgramRequest(.success(request), from: tab.id, policy: .allow, requester: nil, mac: "Test MacBook") { sent = $0 }
            return try sent.map { try ChannelAnswer.decode($0) }
        }
        store.programChangePreparer = ProgramChangeFixture.renaming(store)
        #expect(try receive(.projectCreate, ProgramChangeFixture.asking()) == nil)
        #expect(tab.remote?.requestOffers.isBusy == true)
        #expect(try reply(receive(.notify, ["title": .string("Done")])).result == .recorded)
        #expect(tab.remote?.requestOffers.isBusy == true)
        #expect(mine.title == "Mine")
    }
}
