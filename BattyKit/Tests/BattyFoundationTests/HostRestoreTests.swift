// HostRestoreTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattyKitTestSupport
import BattyXPCCore
import Foundation
import HostProtocol
import Testing

nonisolated struct HostRestorePlannerTests {
    private func info(_ id: UUID, _ state: HostSessionInfo.State, paneID: UUID? = nil, sessionID: UUID? = nil, attached: Bool = false, created: TimeInterval = 0) -> HostSessionInfo {
        HostSessionInfo(id: id, pid: 100, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: created), state: state, clientMetadata: HostClientPlacement(paneID: paneID, sessionID: sessionID).encoded(), attached: attached)
    }

    @Test func runningAttachesExitedIsShownAndMissingOrClosingStartFresh() {
        let running = UUID(), exited = UUID(), missing = UUID(), closing = UUID()
        let plan = HostRestorePlanner.plan(
            restoredTabIDs: [running, exited, missing, closing],
            restoredPaneIDs: [],
            sessions: [info(running, .running), info(exited, .exited(status: 3)), info(closing, .closing)]
        )
        #expect(plan.outcomes == [running: .attach, exited: .exited(status: 3), missing: .fresh, closing: .fresh])
        #expect(plan.claimed == [running, exited])
        #expect(plan.placements.isEmpty)
    }

    @Test func unlistedSessionGoesBackIntoItsRestoredPane() {
        let pane = UUID(), orphan = UUID()
        let terminal = info(orphan, .running, paneID: pane)
        let plan = HostRestorePlanner.plan(restoredTabIDs: [], restoredPaneIDs: [pane], sessions: [terminal])
        #expect(plan.placements == [HostRestorePlanner.Placement(terminal: terminal, destination: .pane(pane))])
        #expect(plan.recovered.isEmpty)
        #expect(plan.claimed == [orphan])
    }

    @Test func everyRunningTerminalIsClaimed() {
        let listed = UUID(), unknownPane = UUID(), noMetadata = UUID(), attached = UUID()
        let plan = HostRestorePlanner.plan(
            restoredTabIDs: [listed],
            restoredPaneIDs: [UUID()],
            sessions: [
                info(listed, .running),
                info(unknownPane, .running, paneID: UUID()),
                HostSessionInfo(id: noMetadata, pid: 1, cols: 80, rows: 24, createdAt: Date(), state: .running),
                info(attached, .running, paneID: UUID(), attached: true),
            ]
        )
        #expect(Set(plan.claimed) == [listed, unknownPane, noMetadata, attached])
        #expect(plan.claimed.count == 4)
        #expect(plan.placements.isEmpty)
        #expect(plan.recovered.flatMap(\.terminals).map(\.id) == [unknownPane, noMetadata])
    }

    @Test func unlistedTerminalGoesToItsSessionWhenThePaneIsGone() {
        let session = UUID(), terminal = info(UUID(), .running, paneID: UUID(), sessionID: session)
        let plan = HostRestorePlanner.plan(restoredTabIDs: [], restoredPaneIDs: [UUID()], restoredSessionIDs: [session], sessions: [terminal])
        #expect(plan.placements == [HostRestorePlanner.Placement(terminal: terminal, destination: .session(session))])
        #expect(plan.recovered.isEmpty)
    }

    @Test func unknownTerminalsAreGroupedByTheirOldSession() {
        let a = UUID(), b = UUID()
        let first = info(UUID(), .running, paneID: UUID(), sessionID: a, created: 1)
        let second = info(UUID(), .running, paneID: UUID(), sessionID: b, created: 2)
        let third = info(UUID(), .running, paneID: UUID(), sessionID: a, created: 3)
        let plan = HostRestorePlanner.plan(restoredTabIDs: [], restoredPaneIDs: [], sessions: [third, second, first])
        #expect(plan.recovered == [
            HostRestorePlanner.RecoveredSession(id: a, terminals: [first, third]),
            HostRestorePlanner.RecoveredSession(id: b, terminals: [second]),
        ])
    }

    @Test func terminalsWithoutMetadataShareOneSession() {
        let bare = (0..<2).map { HostSessionInfo(id: UUID(), pid: 1, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: TimeInterval($0)), state: .running) }
        let plan = HostRestorePlanner.plan(restoredTabIDs: [], restoredPaneIDs: [], sessions: bare)
        #expect(plan.recovered == [HostRestorePlanner.RecoveredSession(id: nil, terminals: bare)])
    }

    @Test func attachedElsewhereIsClaimedButNotShown() {
        let pane = UUID(), other = info(UUID(), .running, paneID: pane, attached: true)
        let plan = HostRestorePlanner.plan(restoredTabIDs: [], restoredPaneIDs: [pane], sessions: [other])
        #expect(plan.claimed == [other.id])
        #expect(plan.placements.isEmpty && plan.recovered.isEmpty)
    }

    @Test func unlistedExitedTerminalIsNotClaimed() {
        let pane = UUID()
        let plan = HostRestorePlanner.plan(restoredTabIDs: [], restoredPaneIDs: [pane], sessions: [info(UUID(), .exited(status: 0), paneID: pane), info(UUID(), .closing, paneID: pane)])
        #expect(plan.claimed.isEmpty)
        #expect(plan.placements.isEmpty && plan.recovered.isEmpty)
    }

    @Test func aTabClosedBeforeTheReplyIsNotRecovered() {
        let pane = UUID(), closedRestored = UUID(), known = UUID()
        let plan = HostRestorePlanner.plan(restoredTabIDs: [closedRestored], restoredPaneIDs: [pane], knownTabIDs: [known], sessions: [info(closedRestored, .running, paneID: pane), info(known, .running, paneID: pane)])
        #expect(plan.placements.isEmpty && plan.recovered.isEmpty)
        #expect(Set(plan.claimed) == [closedRestored, known])
    }

    @Test func placementComesFromTheSpecsBattyIDs() {
        let pane = UUID(), session = UUID()
        let spec = SpawnSpec(path: "/bin/zsh", argv: ["-zsh"], env: ["BATTY_PANE_ID": pane.uuidString, "BATTY_SESSION_ID": session.uuidString], cwd: "/", cols: 80, rows: 24)
        #expect(HostClientPlacement.decode(HostClientPlacement(spec: spec).encoded()) == HostClientPlacement(paneID: pane, sessionID: session))
    }
}

private final class CountingNotifier: BellNotifying {
    private(set) var posts = 0
    func post(for entry: BellFeedEntry, banner: BellBannerText, playSound: Bool) { posts += 1 }
    func postFootprintWarning(title: String, body: String, identifier: String) { posts += 1 }
    func postReminder(_ fired: FiredReminder, projectID: UUID?, sessionTitle: String) { posts += 1 }
}

@MainActor
struct HostRestoreCoordinatorTests {
    /// A client that never connects; `send` reports failure and does nothing.
    private let client = HostClient(opener: FailingOpener(), protocolVersion: HostProtocolVersion.current)

    private func restoredTab(_ coordinator: HostRestoreCoordinator, transport: FakeTransport) -> TabRuntime {
        let factory = HostBridgeFactory { id, inputs in
            HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: transport, mode: .restore)
        }
        return coordinator.makeTab(HostLayoutSnapshot.Tab(id: UUID(), titleOverride: "t", workingDirectory: "/tmp"), factory: factory)
    }

    @Test func helperReplyResolvesEveryRestoredTab() throws {
        let coordinator = HostRestoreCoordinator()
        let running = FakeTransport(), exited = FakeTransport(), missing = FakeTransport()
        let runningTab = restoredTab(coordinator, transport: running)
        let exitedTab = restoredTab(coordinator, transport: exited)
        let missingTab = restoredTab(coordinator, transport: missing)
        #expect(coordinator.pendingTabIDs == [runningTab.id, exitedTab.id, missingTab.id])
        #expect(runningTab.titleOverride == "t")
        for tab in [runningTab, exitedTab, missingTab] {
            tab.hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        }
        #expect(running.calls.isEmpty && exited.calls.isEmpty && missing.calls.isEmpty)

        coordinator.apply([
            HostSessionInfo(id: runningTab.id, pid: 1, cols: 80, rows: 24, createdAt: Date(), state: .running),
            HostSessionInfo(id: exitedTab.id, pid: 2, cols: 80, rows: 24, createdAt: Date(), state: .exited(status: 1)),
        ], client: client, store: AppStateStore())

        #expect(running.calls == [.attach(runningTab.id), .resize(80, 24)])
        #expect(exited.calls == [.attach(exitedTab.id), .resize(80, 24)])
        guard case .start(let id, _)? = missing.calls.first else {
            Issue.record("missing Terminal Session should start fresh")
            return
        }
        #expect(id == missingTab.id)
        #expect(coordinator.pendingTabIDs.isEmpty)
    }

    @Test func noReplyStartsEveryRestoredTabFresh() {
        let coordinator = HostRestoreCoordinator()
        let transport = FakeTransport()
        let tab = restoredTab(coordinator, transport: transport)
        coordinator.apply(nil, client: client, store: AppStateStore())
        tab.hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        guard case .start? = transport.calls.first else {
            Issue.record("expected a fresh start")
            return
        }
    }

    enum Reply: CaseIterable { case running, exited, missing, none }

    @Test(arguments: Reply.allCases)
    func everyRestoreOutcomeKeepsTheMark(reply: Reply) throws {
        let agent = HostLayoutSnapshot.Tab(id: UUID(), openedByAgent: true), user = HostLayoutSnapshot.Tab(id: UUID())
        let pane = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: agent.id, tabs: [agent, user])
        let stored = HostLayoutSnapshot.Session(id: UUID(), title: "S", titleOverride: true, colorIndex: 1, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: .pane(pane))
        let coordinator = HostRestoreCoordinator()
        let transport = FakeTransport()
        let factory = HostBridgeFactory { id, inputs in
            HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: transport, mode: .restore)
        }
        let session = try #require(HostLayoutRestorer.makeSession(stored) { tab, _ in coordinator.makeTab(tab, factory: factory) })
        let tabs = session.tree.allPanes.flatMap(\.tabs)
        for tab in tabs { tab.hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0) }
        func info(_ state: HostSessionInfo.State) -> [HostSessionInfo] {
            tabs.map { HostSessionInfo(id: $0.id, pid: 1, cols: 80, rows: 24, createdAt: Date(), state: state) }
        }
        let sessions: [HostSessionInfo]? = switch reply {
        case .running: info(.running)
        case .exited: info(.exited(status: 1))
        case .missing: []
        case .none: nil
        }
        coordinator.apply(sessions, client: client, store: AppStateStore())
        if reply == .exited { transport.emit(.exited(status: 1, runtimeMilliseconds: 1)) }
        #expect(!transport.calls.isEmpty)
        #expect(tabs.map(\.id) == [agent.id, user.id])
        #expect(tabs.map(\.openedByAgent) == [true, false])
    }

    @Test func aTerminalFoundInTheHelperIsNotMarked() throws {
        let agent = HostLayoutSnapshot.Tab(id: UUID(), openedByAgent: true)
        let pane = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: agent.id, tabs: [agent])
        let session = HostLayoutSnapshot.Session(id: UUID(), title: "S", titleOverride: true, colorIndex: 1, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: .pane(pane))
        let store = AppStateStore(layoutSnapshot: HostLayoutSnapshot(windows: [HostLayoutSnapshot.Window(id: UUID(), sessions: [session])]))
        let orphan = UUID()
        store.hostRestore.apply([running(agent.id, pane: pane.id, session: session.id), running(orphan, pane: pane.id, session: session.id)], client: client, store: store)
        let tabs = try #require(store.windows[0].sessions.first?.tree.allPanes.first?.tabs)
        #expect(tabs.map(\.id) == [agent.id, orphan])
        #expect(tabs.map(\.openedByAgent) == [true, false])
    }

    /// The programs may still run in the helper, so it hears nothing that
    /// could end one, also once it answers again.
    @Test func aSilentHelperGivesEveryRestoredTabAShellAndReportsNothing() async throws {
        let opener = SilentOpener()
        let attemptClock = TestClock()
        let client = HostClient(opener: opener, clock: TestClock(), attemptClock: attemptClock, helloTimeout: 5, protocolVersion: HostProtocolVersion.current)
        let started = AsyncMailbox<UUID>()
        let factory = HostBridgeFactory { id, inputs in
            HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: HostSocketTransport(client: client, restoredSessionID: id), mode: .restore) {
                let local = FakeTransport()
                local.duringStart = { started.put(id) }
                return local
            }
        }
        let coordinator = HostRestoreCoordinator()
        let tabs = (0..<2).map { _ in coordinator.makeTab(HostLayoutSnapshot.Tab(id: UUID()), factory: factory) }
        for tab in tabs { tab.hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0) }
        client.start()
        coordinator.run(client: client, store: AppStateStore(), layoutWasDamaged: false)
        _ = await opener.opens.next()
        #expect(await attemptClock.waitForSleepers(1))
        #expect(await attemptClock.advance(by: .seconds(5)) == 1)
        var shells: Set<UUID> = []
        for _ in tabs { if let id = await started.next() { shells.insert(id) } }
        #expect(shells == Set(tabs.map(\.id)))

        client.start()
        let helper = try #require(await opener.opens.next()?.connect())
        helper.send(.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 4242)))
        client.send(.listSessions)
        guard case .hello? = await helper.next() else {
            Issue.record("no hello")
            return
        }
        #expect(await helper.next() == .listSessions)
        helper.close()
    }

    @Test func unlistedSessionIsAddedToItsPaneWithoutTakingFocus() throws {
        let coordinator = HostRestoreCoordinator()
        let store = AppStateStore()
        let pane = try #require(store.windows[0].sessions.first?.tree.allPanes.first)
        let active = pane.activeTabID
        let orphan = UUID()
        coordinator.apply([
            HostSessionInfo(id: orphan, pid: 7, cols: 80, rows: 24, createdAt: Date(), state: .running, clientMetadata: HostClientPlacement(paneID: pane.id, sessionID: nil).encoded()),
        ], client: client, store: store)
        #expect(pane.tabs.last?.id == orphan)
        #expect(pane.activeTabID == active)
        #expect(pane.tabs.last?.hostBridge?.mode == .restore)
    }

    private func running(_ id: UUID, pane: UUID?, session: UUID?, cwd: String? = nil) -> HostSessionInfo {
        HostSessionInfo(id: id, pid: 7, cwd: cwd, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 1), state: .running, clientMetadata: HostClientPlacement(paneID: pane, sessionID: session).encoded())
    }

    /// The last Window closed before the helper answered, and Batty stayed
    /// open, so nothing marks it as quitting when the bridge goes away.
    @Test func aTabDetachedBeforeTheReplyIsNotEnded() async throws {
        let opener = SocketPairOpener()
        // A clock that never advances: no heartbeat, which nothing here answers.
        let client = HostClient(opener: opener, clock: TestClock(), helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current)
        // Already waiting when the client says hello: answering from this
        // actor, busy in a full run, could take longer than the hello timeout.
        opener.helper.send(.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 4242)))
        client.start()
        let coordinator = HostRestoreCoordinator()
        let id = UUID()
        weak var bridge: HostTerminalBridge?
        do {
            let tab = coordinator.makeTab(HostLayoutSnapshot.Tab(id: id), factory: .restoring(client))
            bridge = tab.hostBridge
            tab.hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
            tab.hostBridge?.detach()
        }
        #expect(bridge != nil, "the coordinator still holds it")
        coordinator.apply([running(id, pane: nil, session: nil)], client: client, store: AppStateStore())
        #expect(bridge == nil)

        // Sent last, so everything before it has arrived.
        client.send(.listSessions)
        var seen: [HostMessage] = []
        while let message = await opener.helper.next() {
            if case .listSessions = message { break }
            if case .hello = message { continue }
            seen.append(message)
        }
        #expect(seen == [.restoreComplete(claimed: [id])])
        // Released earlier, it would drop what still waits for the ack.
        withExtendedLifetime(client) {}
    }

    @Test func recoveredSessionKeepsItsIDsAndDoesNotTakeTheSelection() throws {
        let store = AppStateStore()
        let window = store.windows[0]
        let selected = try #require(window.selectedSessionID)
        let sessionID = UUID(), paneID = UUID(), tabs = [UUID(), UUID()]
        HostRestoreCoordinator().apply([
            running(tabs[0], pane: paneID, session: sessionID, cwd: "/tmp"),
            running(tabs[1], pane: UUID(), session: sessionID),
        ], client: client, store: store)

        #expect(window.sessions.count == 2)
        #expect(window.selectedSessionID == selected)
        let recovered = try #require(window.sessions.last)
        #expect(recovered.id == sessionID)
        let pane = try #require(recovered.tree.allPanes.first)
        #expect(recovered.tree.allPanes.count == 1)
        #expect(pane.id == paneID)
        #expect(pane.tabs.map(\.id) == tabs)
        #expect(pane.tabs.allSatisfy { $0.hostBridge?.mode == .restore && $0.sessionID == sessionID })
        #expect(store.bellFeed.entries.isEmpty)
    }

    @Test func terminalWhosePaneIsGoneJoinsItsSessionsVisiblePane() throws {
        let store = AppStateStore()
        let session = try #require(store.windows[0].sessions.first)
        let pane = try #require(session.tree.allPanes.first)
        let orphan = UUID()
        HostRestoreCoordinator().apply([running(orphan, pane: UUID(), session: session.id)], client: client, store: store)
        #expect(store.windows[0].sessions.count == 1)
        #expect(pane.tabs.last?.id == orphan)
    }

    /// A Pane of a kind this build doesn't build leaves its terminal without
    /// a Tab; it is claimed, so it must be shown.
    @Test func aSnapshotPaneThatWasNotBuiltDoesNotHideItsTerminal() throws {
        let unknown = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [], kind: "from-a-newer-batty")
        let known = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [HostLayoutSnapshot.Tab(id: UUID())])
        func session(_ pane: HostLayoutSnapshot.Pane) -> HostLayoutSnapshot.Session {
            HostLayoutSnapshot.Session(id: UUID(), title: "S", titleOverride: true, colorIndex: 1, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: .pane(pane))
        }
        let store = AppStateStore(layoutSnapshot: HostLayoutSnapshot(windows: [HostLayoutSnapshot.Window(id: UUID(), sessions: [session(known), session(unknown)])]))
        #expect(store.windows[0].sessions.count == 1)
        let orphan = UUID()
        store.hostRestore.apply([running(orphan, pane: unknown.id, session: nil)], client: client, store: store)
        #expect(store.windows[0].sessions.last?.tree.allPanes.flatMap(\.tabs).map(\.id) == [orphan])
    }

    @Test func noWindowLeftPlacesNothing() {
        let store = AppStateStore()
        store.terminateHandler = {}
        store.removeWindow(id: store.windows[0].id)
        HostRestoreCoordinator().apply([running(UUID(), pane: nil, session: nil)], client: client, store: store, layoutWasDamaged: true)
        #expect(store.windows.isEmpty)
        #expect(store.bellFeed.entries.map(\.message) == ["Batty couldn't read all of its saved layout."])
    }

    @Test func twoLaunchesInARowDoNotRepeatATerminal() throws {
        let terminals = [running(UUID(), pane: UUID(), session: UUID()), running(UUID(), pane: UUID(), session: UUID())]
        let first = AppStateStore()
        HostRestoreCoordinator().apply(terminals, client: client, store: first)
        let snapshot = HostLayoutSnapshot.capture(windows: first.windows) { _ in nil }

        let second = AppStateStore(layoutSnapshot: snapshot)
        second.hostRestore.apply(terminals, client: client, store: second)
        let tabs = second.windows.flatMap(\.sessions).flatMap { $0.tree.allPanes }.flatMap(\.tabs).map(\.id)
        #expect(second.windows[0].sessions.count == 3)
        #expect(tabs.count == 3)
        #expect(Set(tabs).isSuperset(of: terminals.map(\.id)))
    }

    private func finished(_ store: AppStateStore, record: HostEndedRecord?) async {
        let client = HostClient(opener: FailingOpener(), protocolVersion: HostProtocolVersion.current)
        let coordinator = HostRestoreCoordinator()
        coordinator.run(client: client, store: store, layoutWasDamaged: false, endedRecord: record)
        // Asked later, so its answer reaches main later.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            client.listSessions { _ in DispatchQueue.main.async { continuation.resume() } }
        }
        withExtendedLifetime(coordinator) {}
    }

    @Test func endedTerminalsAddOneRowOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ended-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = HostEndedRecord(directory: folder)
        record.append(.init(date: Date(), reason: .appRemoved, terminals: 3))
        let notifier = CountingNotifier()
        let store = AppStateStore(notifier: notifier)
        await finished(store, record: record)
        let entry = try #require(store.bellFeed.entries.first)
        #expect(store.bellFeed.entries.count == 1)
        #expect(entry.source == .system)
        #expect(entry.message == "Batty's app was gone for an hour, so 3 terminals were ended.")
        #expect(notifier.posts == 0)

        let nextLaunch = AppStateStore()
        await finished(nextLaunch, record: record)
        #expect(nextLaunch.bellFeed.entries.isEmpty)
    }

    /// The helper had to end some while it switched, after the restore pass.
    @Test func terminalsEndedLaterAreReportedAtTheNextConnection() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ended-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = HostEndedRecord(directory: folder)
        let opener = SilentOpener()
        let client = HostClient(opener: opener, clock: TestClock(), attemptClock: TestClock(), protocolVersion: HostProtocolVersion.current)
        let store = AppStateStore()
        await finished(store, record: nil)
        HostRestoreCoordinator().run(client: client, store: store, layoutWasDamaged: false, endedRecord: record)
        client.start()
        await opener.opens.next()?.fail()
        client.queue.sync {}
        record.append(.init(date: Date(), reason: .lostInUpdate, terminals: 1))
        client.start()
        let helper = try #require(await opener.opens.next()?.connect())
        helper.send(.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "t", helperPID: 1)))
        let status = AsyncMailbox<HostClient.Status>()
        client.observeStatus { status.put($0) }
        _ = await status.next { if case .connected = $0 { true } else { false } }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            client.queue.async { DispatchQueue.main.async { continuation.resume() } }
        }
        #expect(store.bellFeed.entries.count == 1)
        helper.close()
    }

    @Test func noRecordNoRow() async {
        let store = AppStateStore()
        await finished(store, record: nil)
        await finished(store, record: HostEndedRecord(directory: FileManager.default.temporaryDirectory.appending(path: "none-\(UUID())")))
        #expect(store.bellFeed.entries.isEmpty)
    }

    @Test func layoutProblemAddsOneRowAndNoBanner() throws {
        let notifier = CountingNotifier()
        let store = AppStateStore(notifier: notifier)
        let coordinator = HostRestoreCoordinator()
        coordinator.apply([running(UUID(), pane: nil, session: nil), running(UUID(), pane: nil, session: UUID())], client: client, store: store, layoutWasDamaged: true)
        let entry = try #require(store.bellFeed.entries.first)
        #expect(store.bellFeed.entries.count == 1)
        #expect(entry.source == .system)
        #expect(entry.message == "Batty couldn't read all of its saved layout. 2 terminals kept running and are in the Sidebar.")
        #expect(notifier.posts == 0)
    }

    @Test func layoutProblemIsReportedWithoutAHelper() {
        let store = AppStateStore()
        HostRestoreCoordinator().apply(nil, client: client, store: store, layoutWasDamaged: true)
        #expect(store.bellFeed.entries.map(\.message) == ["Batty couldn't read all of its saved layout."])
    }

    @Test func noRowWhenTheLayoutWasRead() {
        let store = AppStateStore()
        HostRestoreCoordinator().apply([running(UUID(), pane: nil, session: nil)], client: client, store: store)
        #expect(store.windows[0].sessions.count == 2)
        #expect(store.bellFeed.entries.isEmpty)
    }
}

@MainActor
struct AppStateStoreLayoutRestoreTests {
    @Test func snapshotReplacesTheSeededWindow() {
        let tabID = UUID()
        let paneID = UUID()
        let snapshot = HostLayoutSnapshot(windows: [
            HostLayoutSnapshot.Window(id: UUID(), frame: HostLayoutSnapshot.Rect(x: 0, y: 0, width: 500, height: 400), sessions: [
                HostLayoutSnapshot.Session(id: UUID(), title: "Restored", titleOverride: true, colorIndex: 2, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: paneID,
                                           layout: .pane(HostLayoutSnapshot.Pane(id: paneID, isHidden: false, activeTabID: tabID, tabs: [HostLayoutSnapshot.Tab(id: tabID)]))),
            ], selectedSessionID: nil),
            HostLayoutSnapshot.Window(id: UUID(), frame: nil, sessions: [
                HostLayoutSnapshot.Session(id: UUID(), title: "Second", titleOverride: false, colorIndex: 0, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil,
                                           layout: .pane(HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [HostLayoutSnapshot.Tab(id: UUID())]))),
            ], selectedSessionID: nil),
        ])
        let store = AppStateStore(layoutSnapshot: snapshot)
        #expect(store.windows.map(\.id.value) == snapshot.windows.map(\.id))
        #expect(store.initialWindowID.value == snapshot.windows[0].id)
        #expect(store.windows[0].sessions.map(\.title) == ["Restored"])
        let tab = store.windows[0].sessions[0].tree.allPanes[0].tabs[0]
        #expect(tab.id == tabID)
        #expect(tab.hostBridge?.mode == .restore)
        #expect(store.hostRestore.pendingTabIDs.count == 2)
    }

    @Test func restoredViewPaneIDsAreNotOfferedForPlacement() throws {
        let tabID = UUID(), terminalPaneID = UUID(), viewPaneID = UUID()
        let terminal = HostLayoutSnapshot.Pane(id: terminalPaneID, isHidden: false, activeTabID: tabID, tabs: [HostLayoutSnapshot.Tab(id: tabID)])
        // Hidden, so its content is set up suspended and starts no sampling.
        let view = HostLayoutSnapshot.Pane(id: viewPaneID, isHidden: true, activeTabID: nil, tabs: [], kind: PaneContentKind.processStatus.rawValue)
        func session(_ layout: HostLayoutSnapshot.Node) -> HostLayoutSnapshot.Session {
            HostLayoutSnapshot.Session(id: UUID(), title: "Mixed", titleOverride: false, colorIndex: 0, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: layout)
        }
        let snapshot = HostLayoutSnapshot(
            windows: [HostLayoutSnapshot.Window(id: UUID(), sessions: [session(.pane(terminal))])],
            windowsWithViews: [HostLayoutSnapshot.Window(id: UUID(), sessions: [session(.split(id: UUID(), direction: .horizontal, ratio: 0.5, first: .pane(terminal), second: .pane(view)))])]
        )
        let store = AppStateStore(layoutSnapshot: snapshot)
        let panes = try #require(store.windows.first?.sessions.first?.tree.allPanes)
        #expect(panes.map(\.id) == [terminalPaneID, viewPaneID])
        #expect(panes.map(\.kind) == [.terminal, .processStatus])

        let orphan = UUID()
        let metadata = HostClientPlacement(paneID: viewPaneID, sessionID: nil).encoded()
        store.hostRestore.apply(
            [HostSessionInfo(id: orphan, pid: 7, cols: 80, rows: 24, createdAt: Date(), state: .running, clientMetadata: metadata)],
            client: HostClient(opener: FailingOpener(), protocolVersion: HostProtocolVersion.current),
            store: store
        )
        #expect(panes[1].tabs.allSatisfy { $0.id != orphan })
        #expect(store.windows[0].sessions.last?.tree.allPanes.first?.tabs.map(\.id) == [orphan])
        for pane in panes { pane.content?.tearDown() }
    }

    // MARK: - Reminders (#0808)

    private func reminderSnapshot(_ reminder: SessionReminder, sessionID: UUID = UUID()) -> HostLayoutSnapshot {
        let paneID = UUID()
        return HostLayoutSnapshot(windows: [
            HostLayoutSnapshot.Window(id: UUID(), frame: nil, sessions: [
                HostLayoutSnapshot.Session(id: sessionID, title: "Reminded", titleOverride: true, colorIndex: 3, colorOverride: true, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: paneID,
                                           layout: .pane(HostLayoutSnapshot.Pane(id: paneID, isHidden: false, activeTabID: nil, tabs: [HostLayoutSnapshot.Tab(id: UUID())])),
                                           reminder: HostLayoutSnapshot.Reminder(reminder)),
            ], selectedSessionID: nil),
        ])
    }

    private func instantReminder(minutesFromAnchor: Double) -> SessionReminder {
        SessionReminder(
            createdAt: ReminderFixture.anchor.addingTimeInterval(-3600),
            target: .instant(ReminderFixture.anchor.addingTimeInterval(minutesFromAnchor * 60)),
            note: "restored note")
    }

    private func restoredStore(
        _ reminder: SessionReminder,
        systemNotifications: Bool = true,
        defaults: TestDefaults,
        clock: TestClock,
        notifier: SpyReminderNotifier
    ) -> AppStateStore {
        defaults.defaults.set(systemNotifications, forKey: SettingsPreference.systemNotificationsKey)
        let store = AppStateStore(
            notifier: notifier,
            preferences: defaults.defaults,
            layoutSnapshot: reminderSnapshot(reminder),
            reminderClock: clock,
            reminderCalendar: { ReminderFixture.calendar() })
        store.isBattyActiveProvider = { false }
        return store
    }

    @Test func restoredReminderKeepsItsIDOnTheSameSession() throws {
        let defaults = TestDefaults()
        defer { defaults.tearDown() }
        let notifier = SpyReminderNotifier()
        let reminder = instantReminder(minutesFromAnchor: 15)
        let store = restoredStore(reminder, defaults: defaults, clock: TestClock(now: ReminderFixture.anchor), notifier: notifier)
        let session = try #require(store.windows.first?.sessions.first)
        #expect(session.reminder == reminder)
        #expect(store.reminderScheduler.reminder(forSessionID: session.id)?.id == reminder.id)
        #expect(store.isLiveReminder(id: reminder.id))
        #expect(notifier.scheduled.isEmpty)
        #expect(notifier.reminders.isEmpty)
        #expect(store.firedReminders.items.isEmpty)
    }

    @Test func restoredReminderFiresOnceAtItsDueTime() async throws {
        let defaults = TestDefaults()
        defer { defaults.tearDown() }
        let notifier = SpyReminderNotifier()
        let clock = TestClock(now: ReminderFixture.anchor)
        let reminder = instantReminder(minutesFromAnchor: 15)
        let store = restoredStore(reminder, systemNotifications: true, defaults: defaults, clock: clock, notifier: notifier)
        let recorder = FiringRecorder()
        let original = store.reminderScheduler.onFire
        store.reminderScheduler.onFire = { [recorder] firing in
            original(firing)
            recorder.record(firing)
        }
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(15 * 60))
        let firing = try #require(await recorder.next())
        #expect(firing.reminder.id == reminder.id)
        #expect(notifier.postedIdentifiers == [ScheduledReminderNotification.identifier(for: reminder.id)])
        #expect(store.firedReminders.items.count == 1)
    }

    @Test func aMacOSDeliveryForARestoredLiveReminderIsSuppressed() {
        let defaults = TestDefaults()
        defer { defaults.tearDown() }
        let reminder = instantReminder(minutesFromAnchor: 15)
        let store = restoredStore(reminder, defaults: defaults, clock: TestClock(now: ReminderFixture.anchor), notifier: SpyReminderNotifier())
        #expect(!store.presentNotification(NotificationTapPayload(reminderID: reminder.id)))
    }

    @Test(arguments: [true, false])
    func overdueRestoredReminderIsRecordedLateOnceWithoutABanner(systemNotifications: Bool) async throws {
        let defaults = TestDefaults()
        defer { defaults.tearDown() }
        let notifier = SpyReminderNotifier()
        let clock = TestClock(now: ReminderFixture.anchor)
        let reminder = instantReminder(minutesFromAnchor: -10)
        let store = restoredStore(reminder, systemNotifications: systemNotifications, defaults: defaults, clock: clock, notifier: notifier)
        let session = try #require(store.windows.first?.sessions.first)
        let fired = try #require(store.firedReminders.items.first)
        #expect(store.firedReminders.items.count == 1)
        #expect(fired.id == reminder.id)
        #expect(fired.dueAt == ReminderFixture.anchor.addingTimeInterval(-600))
        #expect(fired.firedAt == ReminderFixture.anchor)
        #expect(fired.note == "restored note")
        #expect(!fired.seen)
        #expect(store.firedReminders.unseenSessionIDs.contains(session.id))
        #expect(session.reminder == nil)
        #expect(store.reminderScheduler.pendingCount == 0)
        #expect(notifier.reminders.isEmpty)
        #expect(!store.remindersFiredThisLaunch.contains(reminder.id))

        store.reminderScheduler.reevaluate()
        await clock.advance(by: .seconds(3600))
        #expect(store.firedReminders.items.count == 1)
        #expect(notifier.reminders.isEmpty)
    }

    @Test func overdueRestoredReminderLeavesALateMacOSDeliveryToShow() {
        let defaults = TestDefaults()
        defer { defaults.tearDown() }
        let reminder = instantReminder(minutesFromAnchor: -10)
        let store = restoredStore(reminder, systemNotifications: true, defaults: defaults, clock: TestClock(now: ReminderFixture.anchor), notifier: SpyReminderNotifier())
        #expect(store.presentNotification(NotificationTapPayload(reminderID: reminder.id)))
    }

    @Test func restoredTomorrowReminderResolvesAgainstTheCurrentCalendar() throws {
        let defaults = TestDefaults()
        defer { defaults.tearDown() }
        let reminder = SessionReminder(
            createdAt: ReminderFixture.anchor.addingTimeInterval(-60),
            target: .wallClock(DateComponents(year: 2026, month: 10, day: 15, hour: 9, minute: 0)),
            note: "tomorrow")
        let store = restoredStore(reminder, defaults: defaults, clock: TestClock(now: ReminderFixture.anchor), notifier: SpyReminderNotifier())
        let session = try #require(store.windows.first?.sessions.first)
        let pending = try #require(store.reminderScheduler.reminder(forSessionID: session.id))
        #expect(pending.id == reminder.id)
        #expect(pending.fireDate(calendar: store.reminderScheduler.calendar) == ReminderFixture.date(2026, 10, 15, 9, 0))
        #expect(store.firedReminders.items.isEmpty)
    }

    @Test func noSnapshotKeepsTheSeededSession() {
        let store = AppStateStore()
        #expect(store.windows.count == 1)
        #expect(store.windows[0].sessions.count == 1)
        #expect(store.hostRestore.pendingTabIDs.isEmpty)
    }
}

@MainActor
struct HostSessionPersistenceTests {
    private func tempFile() -> HostLayoutFile {
        HostLayoutFile(url: FileManager.default.temporaryDirectory.appendingPathComponent("HostSessionPersistenceTests-\(UUID().uuidString)").appendingPathComponent(HostLayoutFile.fileName))
    }

    @Test func writesOnlyWhenTheLayoutChanges() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore()
        #expect(persistence.persist(store: store))
        #expect(!persistence.persist(store: store))
        store.windows[0].addSession(title: "Another")
        #expect(persistence.persist(store: store))
        #expect(file.read()?.windows.first?.sessions.map(\.title).contains("Another") == true)
    }

    @Test func gateOffNeverReadsOrWrites() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let persistence = HostSessionPersistence(file: file, gate: { false })
        #expect(!persistence.persist(store: AppStateStore()))
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        try file.write(try HostLayoutSnapshot.capture(windows: AppStateStore().windows) { _ in nil }.encoded())
        #expect(HostSessionPersistence.launchSnapshot(file: file, gateOn: false) == nil)
        #expect(HostSessionPersistence.launchSnapshot(file: file, gateOn: true) != nil)
    }

    @Test func finalWriteFreezesTheFile() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore()
        persistence.writeFinal(store: store)
        #expect(persistence.isFrozen)
        let written = try Data(contentsOf: file.url)
        store.windows[0].addSession(title: "After quit")
        #expect(!persistence.persist(store: store))
        #expect(try Data(contentsOf: file.url) == written)
    }

    @Test func theWriterCapturesReminderSetEditAndCancel() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let defaults = TestDefaults()
        defer { defaults.tearDown() }
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore(preferences: defaults.defaults, reminderClock: TestClock(now: ReminderFixture.anchor), reminderCalendar: { ReminderFixture.calendar() })
        let sessionID = try #require(store.windows[0].sessions.first?.id)
        persistence.persist(store: store)
        let reminder = try #require(store.setReminder(.after(minutes: 15), note: "first", forSessionID: sessionID))
        #expect(persistence.persist(store: store))
        #expect(file.read()?.windows.first?.sessions.first?.reminder?.id == reminder.id)
        #expect(store.updateReminderNote("second", reminderID: reminder.id, forSessionID: sessionID) != nil)
        #expect(persistence.persist(store: store))
        #expect(file.read()?.windows.first?.sessions.first?.reminder?.note == "second")
        store.cancelReminder(forSessionID: sessionID)
        #expect(persistence.persist(store: store))
        let session = try #require(file.read()?.windows.first?.sessions.first)
        #expect(session.reminder == nil)
    }

    @Test func finalWriteKeepsThePendingReminder() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let defaults = TestDefaults()
        defer { defaults.tearDown() }
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore(preferences: defaults.defaults, reminderClock: TestClock(now: ReminderFixture.anchor), reminderCalendar: { ReminderFixture.calendar() })
        let sessionID = try #require(store.windows[0].sessions.first?.id)
        let reminder = try #require(store.setReminder(.after(minutes: 15), note: "keep", forSessionID: sessionID))
        persistence.writeFinal(store: store)
        #expect(file.read()?.windows.first?.sessions.first?.reminder?.id == reminder.id)
    }

    @Test func readingARowRewritesTheFileWithoutIt() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let waiting = store.windows[0].addSession(title: "waiting")
        store.windows[0].selectedSessionID = store.windows[0].sessions[0].id
        store.recordCLINotification(tabID: waiting.focusedPaneAnyKind.activeTabID, title: "a secret", body: nil, playSound: false)
        #expect(persistence.persist(store: store))
        #expect(try String(contentsOf: file.url, encoding: .utf8).contains("a secret"))

        store.markBellSeen(id: store.bellFeed.entries[0].id)
        #expect(persistence.persist(store: store))
        #expect(try !String(contentsOf: file.url, encoding: .utf8).contains("a secret"))
    }

    @Test func turningKeepRunningOffTakesTheUnreadRowsOut() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        final class Gate { var isOn = true }
        let gate = Gate()
        let persistence = HostSessionPersistence(file: file, gate: { gate.isOn })
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let waiting = store.windows[0].addSession(title: "waiting")
        store.windows[0].selectedSessionID = store.windows[0].sessions[0].id
        store.recordCLINotification(tabID: waiting.focusedPaneAnyKind.activeTabID, title: "a secret", body: nil, playSound: false)
        #expect(persistence.persist(store: store))
        let before = try #require(file.read())
        #expect(before.unread != nil)

        gate.isOn = false
        persistence.forgetUnread()
        #expect(try !String(contentsOf: file.url, encoding: .utf8).contains("a secret"))
        #expect(file.read()?.windows == before.windows)

        gate.isOn = true
        #expect(persistence.persist(store: store))
        #expect(file.read() == before)
    }

    /// The last Window's close writes first and then clears its rows.
    @Test func theFinalWriteHasTheUnreadRows() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let tabID = store.windows[0].sessions[0].focusedPaneAnyKind.activeTabID
        store.seedBellRow(tabID: tabID)
        persistence.writeFinal(store: store)
        store.windows[0].tearDownForWindowClose()
        #expect(store.bellFeed.entries.isEmpty)
        #expect(!persistence.persist(store: store))
        #expect(file.read()?.unread?.bells.map(\.tabID) == [tabID])
    }

    @Test func theFileIsPrivate() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        func mode() throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: file.url.path)[.posixPermissions] as? Int
        }
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore()
        #expect(persistence.persist(store: store))
        #expect(try mode() == 0o600)
        // As an older Batty left it.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.url.path)
        store.windows[0].addSession(title: "Another")
        #expect(persistence.persist(store: store))
        #expect(try mode() == 0o600)
    }

    private static let damaged = Data("{\"schema\":1,\"windows\":[tr".utf8)

    @Test func aDamagedFileIsSetAsideBeforeTheFirstWrite() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        try file.write(Self.damaged)
        let persistence = HostSessionPersistence(file: file, gate: { true })
        #expect(persistence.loadForLaunch(gateOn: true) == nil)
        #expect(persistence.launchReadWasDamaged)
        let store = AppStateStore()
        #expect(persistence.persist(store: store))
        #expect(try file.setAsideFiles().map { try Data(contentsOf: $0) } == [Self.damaged])
        #expect(file.load().isClean)

        store.windows[0].addSession(title: "Later")
        #expect(persistence.persist(store: store))
        #expect(file.setAsideFiles().count == 1)
    }

    @Test func anEmptyLayoutSetsADamagedFileAsideInsteadOfRemovingIt() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        try file.write(Self.damaged)
        let store = AppStateStore()
        store.terminateHandler = {}
        store.removeWindow(id: store.windows[0].id)
        #expect(HostSessionPersistence(file: file, gate: { true }).persist(store: store))
        #expect(file.load() == .missing)
        #expect(try file.setAsideFiles().map { try Data(contentsOf: $0) } == [Self.damaged])
    }

    /// The read error has passed by the first write, but this launch ran
    /// without the layout.
    @Test func aFailedLaunchReadIsSetAsideEvenIfItReadsNow() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: file.url, withIntermediateDirectories: true)
        let persistence = HostSessionPersistence(file: file, gate: { true })
        #expect(persistence.loadForLaunch(gateOn: true) == nil)
        try FileManager.default.removeItem(at: file.url)
        let old = AppStateStore()
        old.windows[0].addSession(title: "Old work")
        let good = try HostLayoutSnapshot.capture(windows: old.windows) { _ in nil }.encoded()
        try file.write(good)

        #expect(persistence.persist(store: AppStateStore()))
        #expect(try file.setAsideFiles().map { try Data(contentsOf: $0) } == [good])
    }

    @Test func aCleanFileIsNotSetAside() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let old = AppStateStore()
        old.windows[0].addSession(title: "Old work")
        try file.write(try HostLayoutSnapshot.capture(windows: old.windows) { _ in nil }.encoded())
        let persistence = HostSessionPersistence(file: file, gate: { true })
        #expect(persistence.loadForLaunch(gateOn: true)?.windows.first?.sessions.count == 2)
        #expect(!persistence.launchReadWasDamaged)
        #expect(persistence.persist(store: AppStateStore()))
        #expect(file.setAsideFiles().isEmpty)
        #expect(file.read()?.windows.first?.sessions.count == 1)
    }

    /// Fails the injected step until told otherwise.
    private nonisolated final class FailingDisk: @unchecked Sendable {
        private let lock = NSLock()
        private var failing = true
        func recover() { lock.withLock { failing = false } }
        func check() throws { if lock.withLock({ failing }) { throw CocoaError(.fileWriteOutOfSpace) } }
    }

    @Test func aFailedWriteKeepsTheOldFileAndRetries() throws {
        let disk = FailingDisk()
        let plain = tempFile()
        defer { try? FileManager.default.removeItem(at: plain.url.deletingLastPathComponent()) }
        let old = AppStateStore()
        old.windows[0].addSession(title: "Old work")
        let good = try HostLayoutSnapshot.capture(windows: old.windows) { _ in nil }.encoded()
        try plain.write(good)
        let file = HostLayoutFile(url: plain.url, operations: .init(write: { data, url in
            try disk.check()
            try data.write(to: url, options: .atomic)
        }))
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore()
        #expect(!persistence.persist(store: store))
        #expect(try Data(contentsOf: plain.url) == good)
        disk.recover()
        #expect(persistence.persist(store: store))
        #expect(plain.read()?.windows.first?.sessions.count == 1)
    }

    @Test func aFailedSetAsideNeverOverwrites() throws {
        let disk = FailingDisk()
        let plain = tempFile()
        defer { try? FileManager.default.removeItem(at: plain.url.deletingLastPathComponent()) }
        try plain.write(Self.damaged)
        let file = HostLayoutFile(url: plain.url, operations: .init(move: { from, to in
            try disk.check()
            try FileManager.default.moveItem(at: from, to: to)
        }))
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore()
        #expect(!persistence.persist(store: store))
        #expect(try Data(contentsOf: plain.url) == Self.damaged)
        disk.recover()
        #expect(persistence.persist(store: store))
        #expect(plain.load().isClean)
        #expect(plain.setAsideFiles().count == 1)
    }

    /// Every Session closed: nothing to restore next launch.
    @Test func emptyLayoutRemovesTheFile() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore()
        persistence.persist(store: store)
        let session = try #require(store.windows[0].sessions.first)
        store.windows[0].removeSession(id: session.id)
        #expect(persistence.persist(store: store))
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        #expect(HostSessionPersistence.launchSnapshot(file: file, gateOn: true) == nil)
    }
}

@MainActor
struct HostRestartTests {
    @Test func menuItemFollowsTheSetting() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let defaults = testDefaults.defaults
        defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(!HostRestart.isAvailable(defaults: defaults))
        defaults.set(true, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(HostRestart.isAvailable(defaults: defaults))
        defaults.removeObject(forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(HostRestart.isAvailable(defaults: defaults))
    }

    @Test func cancelledQuitMeansNoRestart() {
        var terminated = false
        HostRestart.request(preconfirmedQuit: PreconfirmedQuit()) {
            terminated = true
            HostRestart.quitRequestReceived()
        }
        #expect(terminated)
        #expect(HostRestart.isRequested)
        HostRestart.cancel()
        #expect(!HostRestart.isRequested)
    }

    /// `terminate` returned without asking the delegate (a modal session):
    /// no quit is coming, so a later Cmd-Q must not restart.
    @Test func terminateThatNeverAskedTheDelegateDropsTheRequest() {
        HostRestart.request(preconfirmedQuit: PreconfirmedQuit()) {}
        #expect(!HostRestart.isRequested)
    }

    @Test func pendingQuitKeepsTheRequest() {
        HostRestart.request(preconfirmedQuit: PreconfirmedQuit()) { HostRestart.quitRequestReceived() }
        #expect(HostRestart.isRequested)
        HostRestart.cancel()
    }

    /// File › Restart → `applicationShouldTerminate` (no "Quit Batty?", the
    /// quit is preconfirmed) → `.terminateNow` → the relauncher, spawned
    /// exactly once.
    @Test func restartSpawnsTheRelauncherOnce() {
        let store = AppStateStore()
        let quit = PreconfirmedQuit()
        var spawned: [[String]] = []
        let spawn: ([String]) -> Result<pid_t, POSIXError> = { spawned.append($0); return .success(99) }
        let outcome = FileManager.default.temporaryDirectory.appendingPathComponent("restart-\(UUID().uuidString).txt")
        HostRestart.request(preconfirmedQuit: quit) {
            HostRestart.quitRequestReceived()
            let reply = store.handleTerminateRequest(promptsEditor: false, preconfirmedQuit: quit, confirm: { _ in false }, reply: { _ in })
            #expect(reply == .terminateNow)
            #expect(HostRestart.isRequested)
            for _ in 0..<2 {
                HostRestart.launchRelauncherIfRequested(pid: 4321, bundleURL: URL(fileURLWithPath: "/Applications/Batty Beta.app"), bundleIdentifier: "co.sstools.Batty.beta", outcomeURL: outcome, spawn: spawn)
            }
        }
        #expect(spawned.count == 1)
        let argv = spawned.first
        #expect(argv?.first == "/bin/sh")
        #expect(argv?.suffix(5) == ["4321", "/Applications/Batty Beta.app", "co.sstools.Batty.beta", outcome.path, "/usr/bin/open"])
        #expect(!HostRestart.isRequested)
    }

    /// `.terminateLater` (the Project Editor's question): `terminate`
    /// returns while the quit is pending, and the deferred "proceed" still
    /// relaunches.
    @Test func deferredQuitStillRelaunches() {
        var spawned = 0
        HostRestart.request(preconfirmedQuit: PreconfirmedQuit()) { HostRestart.quitRequestReceived() }
        #expect(HostRestart.isRequested)
        HostRestart.launchRelauncherIfRequested(pid: 1, bundleURL: URL(fileURLWithPath: "/tmp/x.app"), bundleIdentifier: "x", outcomeURL: URL(fileURLWithPath: "/tmp/x.txt")) { _ in
            spawned += 1
            return .success(2)
        }
        #expect(spawned == 1)
    }

    @Test func restartMarksAPreconfirmedQuitBeforeTerminate() {
        let quit = PreconfirmedQuit()
        let quitGuard = HostQuitGuard(control: RecordingSuddenTermination())
        var pendingAtTerminate: PreconfirmedQuit.Reason?
        HostRestart.request(quitGuard: quitGuard, preconfirmedQuit: quit) {
            pendingAtTerminate = quit.pending
            HostRestart.quitRequestReceived()
        }
        #expect(pendingAtTerminate == .restart)
        HostRestart.cancel(quitGuard: quitGuard)
        #expect(!HostRestart.isRequested)
    }

    @Test func restartSkipsTheQuitAlert() {
        let store = AppStateStore()
        let quit = PreconfirmedQuit()
        let quitGuard = HostQuitGuard(control: RecordingSuddenTermination())
        var confirmCalls = 0
        var reply: NSApplication.TerminateReply?
        HostRestart.request(quitGuard: quitGuard, preconfirmedQuit: quit) {
            HostRestart.quitRequestReceived()
            reply = store.handleTerminateRequest(
                promptsEditor: false,
                preconfirmedQuit: quit,
                confirm: { _ in confirmCalls += 1; return false },
                reply: { _ in }
            )
        }
        #expect(reply == .terminateNow)
        #expect(confirmCalls == 0)
        #expect(quit.pending == nil)
        #expect(HostRestart.isRequested)
        HostRestart.cancel(quitGuard: quitGuard)
        #expect(!HostRestart.isRequested)
    }

    /// A Restart refused before the delegate was asked leaves no mark, so
    /// the next Cmd-Q still asks "Quit Batty?".
    @Test func droppedRestartClearsTheMark() {
        let store = AppStateStore()
        let quit = PreconfirmedQuit()
        HostRestart.request(quitGuard: HostQuitGuard(control: RecordingSuddenTermination()), preconfirmedQuit: quit) {}
        #expect(quit.pending == nil)
        #expect(!HostRestart.isRequested)
        var confirmCalls = 0
        let reply = store.handleTerminateRequest(
            promptsEditor: false,
            preconfirmedQuit: quit,
            confirm: { _ in confirmCalls += 1; return false },
            reply: { _ in }
        )
        #expect(confirmCalls == 1)
        #expect(reply == .terminateCancel)
    }

    @Test func plainQuitSpawnsNothing() {
        var spawned = 0
        HostRestart.launchRelauncherIfRequested(pid: 1, bundleURL: URL(fileURLWithPath: "/tmp/x.app"), bundleIdentifier: "x", outcomeURL: URL(fileURLWithPath: "/tmp/x.txt")) { _ in
            spawned += 1
            return .success(2)
        }
        #expect(spawned == 0)
    }
}
