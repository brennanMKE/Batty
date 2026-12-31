// MissedAlertIntakeTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattyKitTestSupport
import Foundation
import HostProtocol
import Testing

/// What rang while Batty was closed, as the user gets it at the next launch (#1008).
@MainActor
final class MissedAlertIntakeTests {
    private let testDefaults = TestDefaults()
    private let client = HostClient(opener: FailingOpener(), protocolVersion: HostProtocolVersion.current)
    private let coordinator = HostRestoreCoordinator(clock: TestClock())
    private let notifier = SpyBellNotifier()
    private let store: AppStateStore
    private var transports: [UUID: FakeTransport] = [:]
    private let evening = Date(timeIntervalSince1970: 1_700_000_000)

    init() {
        store = AppStateStore(notifier: notifier, preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { false }
    }

    @MainActor deinit { testDefaults.tearDown() }

    /// Restored Tabs, each alone in a Session that isn't selected.
    private func restored(_ count: Int) throws -> [TabRuntime] {
        try (0..<count).map { _ in
            let id = UUID()
            let transport = FakeTransport(keepsRunningAfterQuit: true)
            transports[id] = transport
            let factory = HostBridgeFactory { id, inputs in HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: transport, mode: .restore) }
            let tab = coordinator.makeTab(HostLayoutSnapshot.Tab(id: id), factory: factory)
            store.windows[0].adoptRecoveredSession(id: UUID(), paneID: UUID(), tabs: [tab], folder: nil)
            return try #require(store.windows[0].locate(tabID: id)?.tab)
        }
    }

    private func after(_ minutes: Double) -> Date { evening.addingTimeInterval(minutes * 60) }
    private func said(_ text: String, _ minutes: Double) -> MissedAlerts { MissedAlerts(.notification(title: "", body: text), at: after(minutes)) }
    private func rang(_ minutes: Double) -> MissedAlerts { MissedAlerts(.bell, at: after(minutes)) }

    /// The restore pass: each Tab with what the helper says it missed.
    private func apply(_ tabs: [(TabRuntime, MissedAlerts?)], state: HostSessionInfo.State = .running) {
        coordinator.apply(tabs.map { tab, missed in
            HostSessionInfo(id: tab.id, pid: 7, cols: 80, rows: 24, createdAt: evening, state: state, missedAlerts: missed)
        }, client: client, store: store)
    }

    /// Whatever a bridge handed to the main queue has run.
    private func mainTurn() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    private func attach(_ tab: TabRuntime, _ missed: MissedAlerts?) async {
        if let missed { transports[tab.id]?.emit(.missedAlerts(missed)) }
        transports[tab.id]?.emit(.attached)
        await mainTurn()
        // The next in line starts to listen in that turn.
        await mainTurn()
    }

    private var texts: [String?] { store.bellFeed.entries.map(\.message) }

    @Test func oneTabGetsItsOwnNotification() async throws {
        let tabs = try restored(3)
        let missed = said("needs you", 5)
        apply([(tabs[0], nil), (tabs[1], missed), (tabs[2], nil)])
        for tab in tabs { await attach(tab, tab === tabs[1] ? missed : nil) }
        #expect(texts == ["needs you"])
        #expect(notifier.postedEntries.map(\.tabID) == [tabs[1].id])
        #expect(notifier.summaries.isEmpty)
    }

    @Test func manyTabsGetOneSummary() async throws {
        let tabs = try restored(12)
        let missed = tabs.indices.map { said("n\($0)", Double($0)) }
        apply(Array(zip(tabs, missed)))
        for (tab, missed) in zip(tabs, missed) { await attach(tab, missed) }
        #expect(texts == (0..<12).reversed().map { "n\($0)" })
        #expect(notifier.postedEntries.isEmpty)
        #expect(notifier.summaries.map(\.body) == ["12 tabs rang while Batty was closed."])
        #expect(notifier.summaries.first?.newest.tabID == tabs[11].id)
        #expect(store.bellDecisionHistory.records.map(\.outcome) == Array(repeating: .suppressed(.groupedAtLaunch), count: 12))
    }

    /// The summary leaves Notification Center with the last of its rows.
    @Test func theSummaryGoesWithItsRows() async throws {
        let tabs = try restored(2)
        apply([(tabs[0], rang(1)), (tabs[1], rang(2))])
        for tab in tabs { await attach(tab, rang(1)) }
        let id = try #require(notifier.summaries.first?.id)
        store.markBellSeen(id: store.bellFeed.entries[0].id)
        #expect(!notifier.withdrawn.contains([id]))
        store.markBellSeen(id: store.bellFeed.entries[1].id)
        #expect(notifier.withdrawn.contains([id]))
    }

    @Test func aBellAndANotificationAreOneRow() async throws {
        let tab = try restored(1)[0]
        var missed = said("done", 1)
        missed.note(.bell, at: after(2))
        apply([(tab, missed)])
        await attach(tab, missed)
        #expect(texts == ["done"])
        #expect(store.bellFeed.entries.map(\.repeatCount) == [1])
        #expect(tab.unseenBellCount == 1)
        #expect(tab.bellCount == 1)
    }

    @Test func rowsKeepTheirTimeAndTheOrderTheyRangIn() async throws {
        let tabs = try restored(3)
        let missed = [said("second", 20), said("third", 30), rang(10)]
        apply(Array(zip(tabs, missed)))
        // One that rang after the launch is the newest.
        for (tab, missed) in zip(tabs, missed) { await attach(tab, missed) }
        transports[tabs[2].id]?.emit(.output(Data("\u{1B}]9;now\u{07}".utf8)))
        await mainTurn()
        #expect(texts == ["now", "third", "second", nil])
        #expect(store.bellFeed.entries.dropFirst().map(\.timestamp) == [after(30), after(20), after(10)])
        #expect(store.bellFeed.latestUnreadEntry?.message == "now")
    }

    /// The Mac's clock was set back since.
    @Test func aTimeAheadOfNowIsNow() async throws {
        let tab = try restored(1)[0]
        let missed = MissedAlerts(.bell, at: .distantFuture)
        apply([(tab, missed)])
        await attach(tab, missed)
        #expect(try #require(store.bellFeed.entries.first).timestamp <= Date())
    }

    @Test func aRowAppearsBeforeTheOthersAnswered() async throws {
        let tabs = try restored(2)
        apply([(tabs[0], rang(1)), (tabs[1], rang(2))])
        await attach(tabs[0], rang(1))
        #expect(store.bellFeed.entries.map(\.tabID) == [tabs[0].id])
        #expect(notifier.postedEntries.isEmpty && notifier.summaries.isEmpty)
        await attach(tabs[1], rang(2))
        #expect(notifier.summaries.count == 1)
    }

    @Test func mutedSessionsAreNotCounted() async throws {
        let tabs = try restored(2)
        store.sessions.last?.notificationsMuted = true
        apply([(tabs[0], rang(1)), (tabs[1], rang(2))])
        for tab in tabs { await attach(tab, rang(1)) }
        #expect(store.bellFeed.entries.map(\.tabID) == [tabs[0].id])
        #expect(notifier.postedEntries.map(\.tabID) == [tabs[0].id])
        #expect(notifier.summaries.isEmpty)
    }

    @Test(arguments: [true, false])
    func aTabThatFailsOrIsClosedDoesNotHoldTheRestUp(isClosed: Bool) async throws {
        let tabs = try restored(3)
        apply(tabs.map { ($0, rang(1)) })
        await attach(tabs[0], rang(1))
        if isClosed { store.closeTab(id: tabs[1].id) } else { transports[tabs[1].id]?.emit(.failed("no")) }
        await mainTurn()
        await mainTurn()
        await attach(tabs[2], rang(3))
        #expect(notifier.summaries.map(\.body) == ["2 tabs rang while Batty was closed."])
    }

    @Test func theFrontTabsAlertIsDropped() async throws {
        let tab = try restored(1)[0]
        store.isBattyActiveProvider = { true }
        store.windows[0].setSelectedSession(id: try #require(store.sessions.last).id)
        store.windows[0].setWindowVisible(true)
        try #require(store.windows[0].locate(tabID: tab.id)?.isFocused == true)
        try #require(store.userIsLooking(at: store.windows[0], battyActive: true))
        apply([(tab, rang(1))])
        await attach(tab, rang(1))
        #expect(store.bellFeed.entries.isEmpty)
        #expect(notifier.postedEntries.isEmpty)
    }

    /// It said that it was done, and ended. Nobody would hear of it before the
    /// Tab is shown.
    @Test func aProgramThatEndedWhileAwayIsHeardToo() async throws {
        let tabs = try restored(2)
        apply([(tabs[0], said("done", 1)), (tabs[1], nil)], state: .exited(status: 0))
        #expect(transports[tabs[0].id]?.calls == [.attach(tabs[0].id)])
        #expect(transports[tabs[1].id]?.calls.isEmpty == true, "it has nothing to say")
        await attach(tabs[0], said("done", 1))
        transports[tabs[0].id]?.emit(.exited(status: 0, runtimeMilliseconds: 1))
        await mainTurn()
        #expect(texts == ["done"])
        // The first showing is as before: the end is told, and a new shell starts.
        tabs[0].hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transports[tabs[0].id]?.emit(.attached)
        transports[tabs[0].id]?.emit(.exited(status: 0, runtimeMilliseconds: 1))
        #expect(transports[tabs[0].id]?.calls.contains(.forget) == true)
        await mainTurn()
        #expect(texts == ["done"])
    }

    /// After a lost connection the helper has a moment's alerts too.
    @Test func whatRangWhileTheConnectionWasLostArrivesAsUsual() async throws {
        let tabs = try restored(2)
        apply(tabs.map { ($0, nil) })
        for tab in tabs { await attach(tab, nil) }
        for tab in tabs {
            transports[tab.id]?.emit(.reattaching)
            await attach(tab, MissedAlerts(.bell, at: Date()))
        }
        #expect(notifier.postedEntries.map(\.tabID) == tabs.map(\.id))
        #expect(notifier.summaries.isEmpty)
    }

    /// Its Tab starts a new shell, so it will never tell.
    @Test func aClosingTerminalDoesNotHoldTheRestUp() async throws {
        let tabs = try restored(2)
        let states: [HostSessionInfo.State] = [.closing, .running]
        coordinator.apply(zip(tabs, states).map { tab, state in
            HostSessionInfo(id: tab.id, pid: 7, cols: 80, rows: 24, createdAt: evening, state: state, missedAlerts: rang(1))
        }, client: client, store: store)
        await attach(tabs[1], rang(1))
        #expect(notifier.postedEntries.map(\.tabID) == [tabs[1].id])
    }

    @Test(arguments: [1, 3])
    func nothingIsPostedWithBattyInFront(count: Int) async throws {
        store.isBattyActiveProvider = { true }
        let tabs = try restored(count)
        apply(tabs.map { ($0, rang(1)) })
        for tab in tabs { await attach(tab, rang(1)) }
        #expect(store.bellFeed.unseenCount == count)
        #expect(notifier.postedEntries.isEmpty && notifier.summaries.isEmpty)
    }

    /// A few servers answer one after the other. Only one notification stays.
    @Test func aLaterBatchReplacesTheNotificationOfTheFirst() async throws {
        let tabs = try restored(3)
        for tab in tabs { store.missedAlerts.expect([tab.id], from: .server(pin: tab.id.uuidString)) }
        func answer(_ index: Int) {
            let row = store.recordMissedAlerts(rang(Double(index)), forTabID: tabs[index].id, banner: false)
            store.postMissedAlerts(row.map { [MissedAlertIntake.Row(id: $0.id, seen: $0.seen)] } ?? [])
        }
        answer(0)
        let first = try #require(notifier.postedEntries.first)
        #expect(notifier.summaries.isEmpty)
        answer(1)
        #expect(notifier.withdrawn == [[first.id]])
        answer(2)
        #expect(notifier.postedEntries.count == 1)
        #expect(notifier.summaries.map(\.body) == ["2 tabs rang while Batty was closed.", "3 tabs rang while Batty was closed."])
        #expect(Set(notifier.summaries.map(\.id)).count == 1)
    }

    @Test func eachServerHasItsOwnBatchAndOneThatIsAwayHoldsNothingBack() {
        var intake = MissedAlertIntake()
        let tabs = (0..<4).map { _ in UUID() }
        let rows = tabs.map { MissedAlertIntake.Row(id: $0, seen: false) }
        intake.expect([tabs[0], tabs[1]], from: .server(pin: "a"))
        intake.expect([tabs[2], tabs[3]], from: .server(pin: "b"))
        func note(_ report: MissedAlertReport, _ index: Int, _ pin: String, row: Bool = true) -> [MissedAlertIntake.Row] {
            intake.note(report, row: row ? rows[index] : nil, tabID: tabs[index], from: .server(pin: pin)) { _ in true }
        }
        #expect(note(.answered(nil), 0, "a").isEmpty)
        #expect(note(.answered(nil), 2, "b").isEmpty)
        #expect(note(.waits, 1, "a", row: false) == [rows[0]])
        #expect(note(.waits, 1, "a", row: false).isEmpty)
        #expect(note(.answered(nil), 1, "a") == [rows[1]])
        #expect(!intake.isCollecting(.server(pin: "a")))
        #expect(note(.answered(nil), 3, "b") == [rows[2], rows[3]])
    }
}
