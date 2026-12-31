// RemoteTabRestoreTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A launch with saved remote Tabs, through `AppStateStore.init`.
@MainActor
struct RemoteTabRestoreTests {
    private let testDefaults = TestDefaults()
    static let pin = "aa11bb22cc33dd44"

    private final class SpecLog {
        let channel = FakeRemoteChannel()
        var requests: [(RemoteServerRef, RemoteTerminalRequest)] = []
    }

    private func makeStore(_ snapshot: HostLayoutSnapshot, flag: Bool = true, optIn: Bool = true, log: SpecLog) -> AppStateStore {
        let defaults = testDefaults.defaults
        defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let flags = FeatureFlags(sharedProjectImages: false, remoteTerminals: flag)
        let store = AppStateStore(preferences: defaults, featureFlags: flags, layoutSnapshot: snapshot, remoteRestoreSpec: { server, request in
            log.requests.append((server, request))
            return RemoteTabSpec(server: server, request: request, channel: log.channel, clock: TestClock())
        })
        store.isBattyActiveProvider = { false }
        return store
    }

    private static func session(_ layout: HostLayoutSnapshot.Node, id: UUID = UUID()) -> HostLayoutSnapshot.Session {
        HostLayoutSnapshot.Session(id: id, title: "S", titleOverride: false, colorIndex: 0, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: layout)
    }

    private static func remoteTab(_ id: UUID, terminal: String, role: String = "controller", title: String? = nil) -> HostLayoutSnapshot.Tab {
        HostLayoutSnapshot.Tab(id: id, titleOverride: title, remote: HostLayoutSnapshot.RemoteTab(serverPin: pin, terminalID: terminal, role: role))
    }

    /// A Session with one remote-only Pane, active Tab the second.
    private struct Fixture {
        let paneID = UUID()
        let first = UUID()
        let second = UUID()
        let sessionID = UUID()

        var snapshot: HostLayoutSnapshot {
            let pane = HostLayoutSnapshot.Pane(id: paneID, isHidden: false, activeTabID: second, tabs: [
                remoteTab(first, terminal: "t1", role: "observer"),
                remoteTab(second, terminal: "t2", title: "deploy"),
            ])
            return HostLayoutSnapshot(windows: [], windowsWithRemote: [HostLayoutSnapshot.Window(id: UUID(), sessions: [session(.pane(pane), id: sessionID)])])
        }
    }

    @Test func aCommandsTabStillStaysAfterItsEnd() throws {
        defer { testDefaults.tearDown() }
        let tabs = [true, nil].map { holds in
            HostLayoutSnapshot.Tab(id: UUID(), titleOverride: nil, remote: HostLayoutSnapshot.RemoteTab(
                serverPin: Self.pin, terminalID: holds == true ? "command" : "shell", role: "controller", holdsAfterExit: holds, openedFor: holds == true ? "asking" : nil))
        }
        let pane = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: tabs[0].id, tabs: tabs)
        let snapshot = HostLayoutSnapshot(windows: [], windowsWithRemote: [HostLayoutSnapshot.Window(id: UUID(), sessions: [Self.session(.pane(pane))])])
        let store = makeStore(snapshot, log: SpecLog())
        let restored = try #require(store.windows.first?.sessions.first?.tree.allPanes.first).tabs
        #expect(restored.map(\.holdsAfterExit) == [true, false])
        #expect(restored.map(\.openedFor) == ["asking", nil])
        #expect(restored.map { $0.terminal.renderedConfig.contains("wait-after-command = true") } == [true, false])
    }

    @Test func launchWithTheGateOpenRestoresRemoteTabsInPlace() throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let log = SpecLog()
        let store = makeStore(fixture.snapshot, log: log)
        let session = try #require(store.windows.first?.sessions.first)
        #expect(session.id == fixture.sessionID)
        let pane = try #require(session.tree.allPanes.first)
        #expect(pane.id == fixture.paneID)
        #expect(pane.tabs.map(\.id) == [fixture.first, fixture.second])
        #expect(pane.activeTabID == fixture.second)
        #expect(pane.tabs[1].titleOverride == "deploy")
        #expect(pane.tabs.allSatisfy { $0.isRemote })
        #expect(pane.tabs.map { $0.remote?.server.pin } == [Self.pin, Self.pin])
        #expect(log.requests.map { $0.1 } == [.restore(terminalID: "t1", savedRole: .observer), .restore(terminalID: "t2", savedRole: .controller)])
        #expect(store.remoteTabs().count == 2)
        // Nothing connects until the paired servers load or a Tab is shown.
        #expect(log.channel.calls.buffered.isEmpty)
    }

    @Test(arguments: [nil, true])
    func aSavedAgreementReachesOnlyItsOwnTab(toControl: Bool?) throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        var snapshot = fixture.snapshot
        guard case .pane(var pane)? = snapshot.windowsWithRemote?[0].sessions[0].layout else {
            Issue.record("expected a Pane")
            return
        }
        pane.tabs[1].remote?.agreed = true
        pane.tabs[1].remote?.agreedToControl = toControl
        snapshot.windowsWithRemote?[0].sessions[0].layout = .pane(pane)
        let store = makeStore(snapshot, log: SpecLog())
        let tabs = try #require(store.windows.first?.sessions.first?.tree.allPanes.first?.tabs)
        #expect(tabs.map { $0.remoteBridge?.persistedRecord?.agreed } == [false, true])
        #expect(tabs.map { $0.remoteBridge?.persistedRecord?.agreedToControl } == [false, toControl == true])
    }

    @Test func restoredRemoteTabKnowsItsTerminalIDBeforeItAttaches() throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let log = SpecLog()
        let store = makeStore(fixture.snapshot, log: log)
        let tabs = store.remoteTabs()
        #expect(tabs.map { $0.remote?.terminalID } == ["t1", "t2"])
        // Known from the record, not from a connection.
        #expect(log.channel.calls.buffered.isEmpty)
        #expect(log.channel.opens.buffered.isEmpty)
    }

    @Test(arguments: [(false, true), (true, false)])
    func launchWithTheGateClosedTouchesNothingRemote(flag: Bool, optIn: Bool) throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let localID = UUID()
        var snapshot = fixture.snapshot
        let local = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [HostLayoutSnapshot.Tab(id: localID)])
        snapshot.windowsWithRemote?[0].sessions.append(Self.session(.pane(local)))
        snapshot.windows = [HostLayoutSnapshot.Window(id: snapshot.windowsWithRemote![0].id, sessions: [Self.session(.pane(local))])]
        let log = SpecLog()
        let store = makeStore(snapshot, flag: flag, optIn: optIn, log: log)
        #expect(store.remoteTabs().isEmpty)
        #expect(store.windows.flatMap(\.sessions).flatMap { $0.tree.allPanes.flatMap(\.tabs) }.map(\.id) == [localID])
        #expect(log.requests.isEmpty)
        #expect(log.channel.calls.buffered.isEmpty)
        #expect(log.channel.opens.buffered.isEmpty)
        #expect(!store.followsRemoteServerNames)
    }

    @Test func restoredTabTakesTheServerNameWhenTheDirectoryLoads() async throws {
        defer { testDefaults.tearDown() }
        let log = SpecLog()
        let store = makeStore(Fixture().snapshot, log: log)
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .unavailable("test") }, gateOn: { true }, localHostName: "Cameron", defaults: TestDefaults().defaults, clock: TestClock())
        store.remoteServerDirectory = directory
        let tab = try #require(store.remoteTabs().first)
        let model = try #require(tab.remote)
        #expect(model.server.name == "server")
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .stopped(.notPaired)))
        #expect(model.stripText == "This Mac isn't paired with server.")

        directory.replace(with: [GatewayPairedServer(pin: Self.pin, name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")])
        #expect(model.server == RemoteServerRef(pin: Self.pin, name: "gordon"))
        #expect(model.stripText == "This Mac isn't paired with gordon.")
        #expect(store.remoteTabs().allSatisfy { $0.remote?.server.name == "gordon" })
    }

    private func namedStore(_ log: SpecLog) throws -> (AppStateStore, RemoteServerDirectory) {
        var snapshot = Fixture().snapshot
        guard case .pane(var pane)? = snapshot.windowsWithRemote?[0].sessions[0].layout else { throw CancellationError() }
        for index in pane.tabs.indices { pane.tabs[index].remote?.serverName = "gordon" }
        snapshot.windowsWithRemote?[0].sessions[0].layout = .pane(pane)
        let store = makeStore(snapshot, log: log)
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .unavailable("test") }, gateOn: { true }, localHostName: "Cameron", defaults: TestDefaults().defaults, clock: TestClock())
        store.remoteServerDirectory = directory
        return (store, directory)
    }

    private static func paired(_ pin: String = pin, shortName: String) -> GatewayPairedServer {
        GatewayPairedServer(pin: pin, name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: shortName)
    }

    @Test func aRestoredTabNamesItsServerBeforeTheListLoads() throws {
        defer { testDefaults.tearDown() }
        let log = SpecLog()
        let (store, directory) = try namedStore(log)
        #expect(log.requests.map { $0.0 } == Array(repeating: RemoteServerRef(pin: Self.pin, name: "gordon"), count: 2))
        let tab = try #require(store.remoteTabs().first)
        let model = try #require(tab.remote)
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .stopped(.notPaired)))
        #expect(model.stripText == "This Mac isn't paired with gordon.")
        // Not paired any more: the saved name stays, here and in the next layout.
        directory.replace(with: [Self.paired("ffeeddccbbaa9988", shortName: "joe")])
        #expect(model.server.name == "gordon")
        let captured = HostLayoutSnapshot.capture(windows: store.windows) { _ in nil }
        #expect(captured.windowsWithRemote?.first?.sessions.first?.layout.panes.first?.tabs.map { $0.remote?.serverName } == ["gordon", "gordon"])
    }

    @Test func theLogNameFollowsARename() throws {
        defer { testDefaults.tearDown() }
        let (store, directory) = try namedStore(SpecLog())
        let bridge = try #require(store.remoteTabs().first?.remoteBridge)
        #expect(bridge.logLabel.contains("server gordon aa11bb22 terminal t1"))
        directory.replace(with: [Self.paired(shortName: "mini")])
        #expect(bridge.logLabel.contains("server mini aa11bb22 terminal t1"))
        #expect(store.remoteTabs().allSatisfy { $0.remote?.server.name == "mini" })
        let captured = HostLayoutSnapshot.capture(windows: store.windows) { _ in nil }
        #expect(captured.windowsWithRemote?.first?.sessions.first?.layout.panes.first?.tabs.map { $0.remote?.serverName } == ["mini", "mini"])
    }

    @Test func restoredRemoteTabsJoinTheRegistryInLayoutOrder() throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let store = makeStore(fixture.snapshot, log: SpecLog())
        let pane = try #require(store.windows.first?.sessions.first?.tree.allPanes.first)
        let bridges = pane.tabs.compactMap(\.remoteBridge)
        #expect(bridges.count == 2)
        #expect(store.remoteControl.holdersForTesting == bridges.map { ObjectIdentifier($0) })
    }

    // MARK: - Listening before the first showing (#1253)

    /// A launch with a local Session in front and remote Tabs `t1` and `t2`
    /// behind it, `t2` in a hidden Pane, on a server that is free to control.
    private func launch(optIn: Bool = true, alertsReportedTo: UInt64? = nil) throws -> (AppStateStore, RemoteServerDirectory, FakeRemoteChannel) {
        func pane(_ terminal: String, hidden: Bool) -> HostLayoutSnapshot.Node {
            var tab = Self.remoteTab(UUID(), terminal: terminal)
            tab.remote?.alertsReportedTo = alertsReportedTo
            return .pane(HostLayoutSnapshot.Pane(id: UUID(), isHidden: hidden, activeTabID: nil, tabs: [tab]))
        }
        let front = Self.session(.pane(HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [HostLayoutSnapshot.Tab(id: UUID())])))
        let behind = Self.session(.split(id: UUID(), direction: .horizontal, ratio: 0.5, first: pane("t1", hidden: false), second: pane("t2", hidden: true)))
        let log = SpecLog()
        log.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info("t1"), RemoteTerminalBridgeFixtures.info("t2")], capabilities: RemoteTerminalBridgeFixtures.offered))
        let snapshot = HostLayoutSnapshot(windows: [], windowsWithRemote: [HostLayoutSnapshot.Window(id: UUID(), sessions: [front, behind], selectedSessionID: front.id)])
        let store = makeStore(snapshot, optIn: optIn, log: log)
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .unavailable("test") }, gateOn: { true }, localHostName: "Cameron", defaults: TestDefaults().defaults, clock: TestClock())
        store.remoteServerDirectory = directory
        store.remoteCalls = FakeGatewayCalls()
        store.startRemoteTerminalRegistry()
        return (store, directory, log.channel)
    }

    private func liveTabs(_ store: AppStateStore, _ channel: FakeRemoteChannel) async throws -> [String: (TabRuntime, FakeRemoteChannel.Open)] {
        var live: [String: (TabRuntime, FakeRemoteChannel.Open)] = [:]
        for _ in store.remoteTabs() {
            let open = try #require(await channel.opens.next())
            open.replay("$ ")
            let owner = try #require(store.remoteTabs().first { $0.remote?.terminalID == open.terminalID })
            live[open.terminalID] = (owner, open)
        }
        return live
    }

    /// The alerts' hop to the main queue was queued before this one.
    private func mainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    @Test func listeningMakesNoTerminalView() async throws {
        defer { testDefaults.tearDown() }
        let (store, directory, channel) = try launch()
        defer { store.remoteTerminalRegistry.stop() }
        #expect(channel.calls.buffered.isEmpty)
        directory.replace(with: [Self.paired(shortName: "gordon")])
        let live = try await liveTabs(store, channel)
        #expect(Set(live.keys) == ["t1", "t2"])
        for (tab, open) in live.values {
            #expect(open.role == .controller)
            #expect(open.handle.sent.buffered.isEmpty)
            #expect(tab.remoteBridge?.currentConnection == .live(.controller))
            #expect(!TerminalHostStore.shared.hasTerminalView(forTabID: tab.id))
        }
        // A rename in Settings loads the list again.
        directory.replace(with: [Self.paired(shortName: "mini")])
        #expect(channel.opens.buffered.isEmpty)
    }

    @Test func aBellInAnUnshownTabAddsARow() async throws {
        defer { testDefaults.tearDown() }
        let (store, directory, channel) = try launch()
        defer { store.remoteTerminalRegistry.stop() }
        directory.replace(with: [Self.paired(shortName: "gordon")])
        let live = try await liveTabs(store, channel)
        // `t2` is in a hidden Pane, which has no view.
        for terminal in ["t1", "t2"] {
            let (tab, open) = try #require(live[terminal])
            open.events(.frame(.output(Data("\u{07}".utf8))))
            open.events(.frame(.output(Data("\u{1B}]777;notify;Build;done\u{07}".utf8))))
            await mainTurn()
            let rows = store.bellFeed.entries.filter { $0.tabID == tab.id }
            #expect(rows.count == 2)
            #expect(rows.contains { $0.source == .osc && $0.message?.contains("done") == true })
            #expect(rows.allSatisfy { !$0.seen })
        }
    }

    /// Both rang while Batty was closed (#1008): a row each, one banner.
    @Test func whatRangWhileBattyWasClosedArrivesOnce() async throws {
        defer { testDefaults.tearDown() }
        let (store, directory, channel) = try launch(alertsReportedTo: 3)
        defer { store.remoteTerminalRegistry.stop() }
        let notifier = SpyBellNotifier()
        store.notifier = notifier
        directory.replace(with: [Self.paired(shortName: "gordon")])
        for _ in 0..<2 {
            #expect(notifier.summaries.isEmpty)
            let open = try #require(await channel.opens.next())
            open.replay("$ \u{07}\u{1B}]9;ask \(open.terminalID)\u{07}")
            await mainTurn()
            #expect(store.bellFeed.entries.contains { $0.message == "ask \(open.terminalID)" && !$0.seen })
        }
        #expect(store.bellFeed.entries.count == 2)
        #expect(notifier.postedEntries.isEmpty)
        #expect(notifier.summaries.map(\.body) == ["2 tabs rang while Batty was closed."])
    }

    @Test func aMutedSessionsBellAddsNone() async throws {
        defer { testDefaults.tearDown() }
        let (store, directory, channel) = try launch()
        defer { store.remoteTerminalRegistry.stop() }
        try #require(store.windows.first?.sessions.last).notificationsMuted = true
        directory.replace(with: [Self.paired(shortName: "gordon")])
        let live = try await liveTabs(store, channel)
        let (tab, open) = try #require(live["t1"])
        open.events(.frame(.output(Data("\u{07}".utf8))))
        await mainTurn()
        #expect(tab.bellCount == 1)
        #expect(store.bellFeed.entries.isEmpty)
    }

    @Test func anUnpairedServersTabIsNotConnected() throws {
        defer { testDefaults.tearDown() }
        let (store, directory, channel) = try launch()
        defer { store.remoteTerminalRegistry.stop() }
        directory.replace(with: [Self.paired("ffeeddccbbaa9988", shortName: "joe")])
        #expect(store.remoteControl.listens.waitingForTesting(pin: Self.pin).count == 2)
        #expect(channel.calls.buffered.isEmpty)
    }

    @Test func theSettingOffConnectsNothing() throws {
        defer { testDefaults.tearDown() }
        let (store, directory, channel) = try launch(optIn: false)
        defer { store.remoteTerminalRegistry.stop() }
        directory.replace(with: [Self.paired(shortName: "gordon")])
        #expect(store.remoteTabs().isEmpty)
        #expect(channel.calls.buffered.isEmpty)
        // Turned off while Tabs wait: the cleared list stops them.
        let (other, list, waiting) = try launch()
        defer { other.remoteTerminalRegistry.stop() }
        list.clear()
        #expect(waiting.calls.buffered.isEmpty)
    }
}
