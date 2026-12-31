// RemoteTabTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// The app side of a remote Tab: the store API's gate, and what quit, the
/// layout snapshot, the close item and new Tabs do with one.
@MainActor
struct RemoteTabTests {
    private let testDefaults = TestDefaults()
    static let server = RemoteServerRef(pin: "aa11bb22", name: "gordon")

    private func spec(_ request: RemoteTerminalRequest = .attach(terminalID: "t1", role: .controller)) -> RemoteTabSpec {
        RemoteTabSpec(server: Self.server, request: request, channel: FakeRemoteChannel(), clock: TestClock())
    }

    private func makeStore(flag: Bool = true, optIn: Bool = true, sessions: [SessionRuntime]? = nil) -> AppStateStore {
        let defaults = testDefaults.defaults
        defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        defaults.set(true, forKey: SettingsPreference.confirmQuitKey)
        defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let flags = FeatureFlags(sharedProjectImages: false, remoteTerminals: flag)
        let store = AppStateStore(sessions: sessions ?? [], preferences: defaults, featureFlags: flags)
        store.isBattyActiveProvider = { false }
        return store
    }

    /// A Pane can't be built empty: start local, then remove the local Tab.
    private func remoteOnlyPane() -> PaneRuntime {
        let local = TabRuntime(hostBridgeFactory: .disabled)
        let pane = PaneRuntime(tabs: [local])
        pane.addRemoteTab(spec())
        pane.removeTab(id: local.id)
        return pane
    }

    @Test(arguments: [(false, true), (true, false), (false, false)])
    func openRemoteTerminalReturnsNilWithTheGateOff(flag: Bool, optIn: Bool) {
        defer { testDefaults.tearDown() }
        let store = makeStore(flag: flag, optIn: optIn)
        let pane = store.sessions[0].tree.allPanes[0]
        #expect(store.openRemoteTerminal(spec(), inPaneID: pane.id) == nil)
        #expect(pane.tabs.count == 1)
        #expect(store.remoteTabs().isEmpty)
    }

    @Test func openRemoteTerminalAddsAConnectingRemoteTab() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let pane = store.sessions[0].tree.allPanes[0]
        let tab = try #require(store.openRemoteTerminal(spec(), inPaneID: pane.id))
        #expect(pane.tabs.count == 2)
        #expect(pane.activeTabID == tab.id)
        #expect(tab.isRemote)
        #expect(tab.remote?.connection == .connecting)
        #expect(tab.remote?.server == Self.server)
        #expect(tab.keepsRunningAfterQuit)
        #expect(tab.needsConfirmClose == false)
        #expect(store.remoteTabs().map(\.id) == [tab.id])
        #expect(store.openRemoteTerminal(spec(), inPaneID: UUID()) == nil)
    }

    @Test func remoteTabsAreNotCounted() {
        defer { testDefaults.tearDown() }
        let pane = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        pane.addRemoteTab(spec())
        pane.addRemoteTab(spec())
        let store = makeStore(sessions: [SessionRuntime(tree: SplitTree(root: .leaf(pane)))])
        #expect(QuitConfirmation.terminalCount(store: store) == QuitTerminalCount(open: 1, closing: 1, remoteRunning: 2))

        let remoteOnly = remoteOnlyPane()
        let other = makeStore(sessions: [SessionRuntime(tree: SplitTree(root: .leaf(remoteOnly)))])
        #expect(QuitConfirmation.terminalCount(store: other) == QuitTerminalCount(open: 0, closing: 0, remoteRunning: 1))
    }

    @Test func remoteTabsAreNotCaptured() throws {
        defer { testDefaults.tearDown() }
        let local = TabRuntime(hostBridgeFactory: .disabled)
        let pane = PaneRuntime(tabs: [local])
        let remote = try #require(pane.addRemoteTab(spec()))
        #expect(pane.activeTabID == remote.id)
        let window = WindowRuntime(sessions: [SessionRuntime(tree: SplitTree(root: .leaf(pane)))], bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))
        let snapshot = HostLayoutSnapshot.capture(windows: [window]) { _ in nil }
        guard case .pane(let captured) = snapshot.windows.first?.sessions.first?.layout else {
            Issue.record("expected the Pane")
            return
        }
        #expect(captured.tabs.map(\.id) == [local.id])
        #expect(captured.activeTabID == local.id)
    }

    @Test func paneWithOnlyRemoteTabsIsDropped() {
        defer { testDefaults.tearDown() }
        let pane = remoteOnlyPane()
        let window = WindowRuntime(sessions: [SessionRuntime(tree: SplitTree(root: .leaf(pane)))], bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))
        #expect(HostLayoutSnapshot.capture(windows: [window]) { _ in nil }.windows.isEmpty)
    }

    @Test func closeItemReadsDisconnectForAConnectedRemoteTab() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let pane = store.sessions[0].tree.allPanes[0]
        let local = try #require(pane.activeTab)
        #expect(store.windows[0].closeFocusedItemTitle == "Close Tab")
        _ = try #require(store.openRemoteTerminal(spec(), inPaneID: pane.id))
        #expect(store.windows[0].closeFocusedItemTitle == "Disconnect")
        pane.activeTabID = local.id
        #expect(store.windows[0].closeFocusedItemTitle == "Close Tab")
    }

    @Test func unreachableTabClosesAsDisconnect() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let pane = store.sessions[0].tree.allPanes[0]
        let tab = try #require(store.openRemoteTerminal(spec(), inPaneID: pane.id))
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .unreachable))
        #expect(tab.remote?.connection == .unreachable)
        #expect(store.windows[0].closeFocusedItemTitle == "Disconnect")
    }

    @Test func aTabKnownToBeOverIsClosedAndNotCountedAsRunning() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let pane = store.sessions[0].tree.allPanes[0]
        let tab = try #require(store.openRemoteTerminal(spec(), inPaneID: pane.id))
        #expect(store.windows[0].closeTitle(of: tab) == "Disconnect")
        #expect(QuitConfirmation.terminalCount(store: store).remoteRunning == 1)
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .connecting, isKnownOver: true))
        #expect(store.windows[0].closeTitle(of: tab) == "Close Tab")
        #expect(store.windows[0].closeFocusedItemTitle == "Close Tab")
        #expect(QuitConfirmation.terminalCount(store: store).remoteRunning == 0)
        #expect(WindowRuntime.rowWithoutEnding(tab) == .onlyCloses)
    }

    @Test func aWaitingTabIsNotCountedAsRunning() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let pane = store.sessions[0].tree.allPanes[0]
        let tab = try #require(store.openRemoteTerminal(spec(.create(workingDirectory: nil, command: nil, labels: [:])), inPaneID: pane.id))
        #expect(QuitConfirmation.terminalCount(store: store).remoteRunning == 1)
        #expect(store.windows[0].closeFocusedItemTitle == "Disconnect")
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: nil, connection: .reconnecting(attempt: 0), createWait: RemoteCreateWait(reason: .rate, seconds: 20)))
        #expect(QuitConfirmation.terminalCount(store: store).remoteRunning == 0)
        #expect(WindowRuntime.rowWithoutEnding(tab) == .onlyCloses)
        #expect(store.windows[0].closeFocusedItemTitle == "Close Tab")
    }

    @Test func newTabDoesNotInheritARemoteWorkingDirectory() throws {
        defer { testDefaults.tearDown() }
        let pane = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let remote = try #require(pane.addRemoteTab(spec()))
        remote.terminal.configuration.workingDirectory = "/srv/on-the-server"
        let added = pane.addTab(inheritingCWDFrom: remote)
        #expect(added.terminal.configuration.workingDirectory != "/srv/on-the-server")
        #expect(!added.isRemote)
    }

    @Test func takeControlCallsTheBridgeOnlyWhenOffered() async throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults)
        directory.replace(with: [GatewayPairedServer(pin: Self.server.pin, name: "gordon", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")])
        store.remoteServerDirectory = directory
        let pane = store.sessions[0].tree.allPanes[0]
        let channel = FakeRemoteChannel()
        let spec = RemoteTabSpec(server: Self.server, request: .attach(terminalID: "t1", role: .observer), channel: channel, clock: TestClock())
        let tab = try #require(store.openRemoteTerminal(spec, inPaneID: pane.id))
        let bridge = try #require(tab.remoteBridge)
        bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        let open = try #require(await channel.opens.next())
        // Not offered while connecting.
        #expect(store.remoteControlAction(for: tab) == nil)
        #expect(!store.performRemoteControl(.takeControl, tabID: tab.id))
        open.events(.frame(.replayEnd))
        tab.remote?.apply(bridge.snapshot)
        #expect(store.remoteControlAction(for: tab) == .takeControl)
        #expect(!store.performRemoteControl(.observeOnly, tabID: tab.id))
        #expect(store.performRemoteControl(.takeControl, tabID: tab.id))
        #expect(try #require(await channel.opens.next()).role == .controller)
    }

    private func pairGordon(_ store: AppStateStore) {
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults)
        directory.replace(with: [GatewayPairedServer(pin: Self.server.pin, name: "gordon", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")])
        store.remoteServerDirectory = directory
    }

    /// An observer Tab whose terminal exited, so it stays open, ended.
    private func openEnded(_ store: AppStateStore, channel: FakeRemoteChannel) async throws -> TabRuntime {
        pairGordon(store)
        let pane = store.sessions[0].tree.allPanes[0]
        let spec = RemoteTabSpec(server: Self.server, request: .attach(terminalID: "t1", role: .observer), channel: channel, clock: TestClock())
        let tab = try #require(store.openRemoteTerminal(spec, inPaneID: pane.id))
        let bridge = try #require(tab.remoteBridge)
        bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        let open = try #require(await channel.opens.next())
        open.events(.frame(.replayEnd))
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        tab.remote?.apply(bridge.snapshot)
        #expect(tab.remote?.connection == .ended(exitCode: 0))
        return tab
    }

    @Test func remoteTabOffersAreNoneForALocalTab() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        pairGordon(store)
        let local = try #require(store.sessions[0].tree.allPanes[0].activeTab)
        #expect(store.remoteTabOffers(for: local) == .none)
        #expect(!store.retryRemoteTab(in: store.windows[0]))
        #expect(store.forgetRemoteTab(in: store.windows[0]) == nil)
    }

    @Test func forgetRemoteTabClosesTheTabOnceTheServerForgets() async throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let channel = FakeRemoteChannel()
        let tab = try await openEnded(store, channel: channel)
        #expect(store.remoteTabOffers(for: tab).forget)
        let task = try #require(store.forgetRemoteTab(in: store.windows[0]))
        guard case .success = await task.value else {
            Issue.record("expected success")
            return
        }
        let forget = await channel.calls.next { if case .forget = $0 { true } else { false } }
        #expect(forget == .forget(Self.server.target, id: "t1"))
        #expect(!store.remoteTabs().contains { $0.id == tab.id })
    }

    @Test func forgetRemoteTabTreatsNotFoundAsForgotten() async throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let channel = FakeRemoteChannel()
        let tab = try await openEnded(store, channel: channel)
        channel.reply { _ in .failure(.belfry(.http(status: 404, message: "not found"))) }
        guard case .success = await store.forgetRemoteTab(tabID: tab.id) else {
            Issue.record("expected success")
            return
        }
        #expect(!store.remoteTabs().contains { $0.id == tab.id })
    }

    @Test func forgetRemoteTabKeepsTheTabWhenTheServerRefuses() async throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let channel = FakeRemoteChannel()
        let tab = try await openEnded(store, channel: channel)
        let refusal = GatewayCallError.belfry(.http(status: 403, message: "not yours"))
        channel.reply { _ in .failure(refusal) }
        guard case .failure(let error) = await store.forgetRemoteTab(tabID: tab.id) else {
            Issue.record("expected failure")
            return
        }
        #expect(error == refusal)
        #expect(store.remoteTabs().contains { $0.id == tab.id })
        let bridge = try #require(tab.remoteBridge)
        tab.remote?.apply(bridge.snapshot)
        let reason = RemoteTerminalError(refusal, operation: .forget, serverName: "gordon").message
        #expect(tab.remote?.statusLine == reason)
        #expect(tab.remote?.stripText == reason)
        #expect(tab.remote?.connection == .ended(exitCode: 0))
    }

    @Test func retryRemoteTabInWindowDoesNothingWhileLive() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        pairGordon(store)
        let pane = store.sessions[0].tree.allPanes[0]
        let channel = FakeRemoteChannel()
        let spec = RemoteTabSpec(server: Self.server, request: .attach(terminalID: "t1", role: .controller), channel: channel, clock: TestClock())
        let tab = try #require(store.openRemoteTerminal(spec, inPaneID: pane.id))
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller)))
        #expect(!store.retryRemoteTab(in: store.windows[0]))
        #expect(channel.opens.buffered.isEmpty)
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .stopped(.refused("busy"))))
        #expect(store.retryRemoteTab(in: store.windows[0]))
    }

    @Test func performRemoteRemedyOpensSettingsOnlyWhenOffered() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        pairGordon(store)
        let pane = store.sessions[0].tree.allPanes[0]
        let tab = try #require(store.openRemoteTerminal(spec(), inPaneID: pane.id))
        var opened = 0
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .stopped(.refused("busy"))))
        let refusedRemedy = store.performRemoteRemedy(tabID: tab.id, openSettings: { opened += 1 })
        #expect(!refusedRemedy)
        #expect(opened == 0)
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .stopped(.notPaired)))
        #expect(store.remoteTabOffers(for: tab).remedy == .openSettings)
        let notPairedRemedy = store.performRemoteRemedy(tabID: tab.id, openSettings: { opened += 1 })
        #expect(notPairedRemedy)
        #expect(opened == 1)
    }

    @Test func aMissingHelperOffersSettingsWithoutAServerList() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        store.remoteServerDirectory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .unavailable("no helper") }, gateOn: { true },
                                                            localHostName: "x", defaults: TestDefaults().defaults, clock: TestClock())
        let pane = store.sessions[0].tree.allPanes[0]
        let tab = try #require(store.openRemoteTerminal(spec(), inPaneID: pane.id))
        var snapshot = RemoteTerminalSnapshot(terminalID: "t1", connection: .reconnecting(attempt: 3))
        tab.remote?.apply(snapshot)
        #expect(store.remoteTabOffers(for: tab) == .none)
        snapshot.trouble = .helperUnavailable(.notRunning)
        tab.remote?.apply(snapshot)
        #expect(tab.remote?.stripText == "Batty's background helper isn't running, so gordon can't be reached. Batty keeps trying.")
        #expect(store.remoteTabOffers(for: tab) == RemoteTabOffers(tryAgain: true, remedy: .openSettings))
        var opened = 0
        let performed = store.performRemoteRemedy(tabID: tab.id, openSettings: { opened += 1 })
        #expect(performed)
        #expect(opened == 1)
        snapshot.trouble = .helperUnavailable(.otherVersion)
        tab.remote?.apply(snapshot)
        #expect(tab.remote?.stripText == "Batty's background helper is from another version. Quit and reopen Batty to reach gordon.")
        store.preferences.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(store.remoteTabOffers(for: tab) == .none)
    }

    private func openObserved(_ store: AppStateStore, clock: TestClock = TestClock()) throws -> TabRuntime {
        let pane = store.sessions[0].tree.allPanes[0]
        let spec = RemoteTabSpec(server: Self.server, request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: clock)
        let tab = try #require(store.openRemoteTerminal(spec, inPaneID: pane.id))
        tab.remote?.announceReadOnly = {}
        return tab
    }

    private func demote(_ tab: TabRuntime, name: String?) {
        var snapshot = RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer))
        snapshot.demotion = RemoteDemotion(sequence: 1, controllerName: name)
        tab.remote?.apply(snapshot)
    }

    /// A never-shown content Window for `store.windows[0]`, made key.
    private func makeKey(_ store: AppStateStore) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        store.registerNSWindow(window, for: store.windows[0].id)
        store.keyWindowProvider = { window }
        return window
    }

    @Test func demotionWhileTypingRecordsOneUnseenRowForTheTab() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let tab = try openObserved(store)
        let window = makeKey(store)
        defer { store.unregisterNSWindow(window) }
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller)))
        store.noteRemoteInput(tabID: tab.id)
        demote(tab, name: "MacBook Pro")
        let rows = store.bellFeed.entries.filter { $0.source == .remote }
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.tabID == tab.id)
        #expect(row.seen == false)
        #expect(row.message == "MacBook Pro took control of \u{201C}\(TabTitleFormatter.chipTitle(for: tab))\u{201D}")
        #expect(tab.unseenBellCount == 1)
    }

    @Test func demotionOfAnUnfocusedTabRecordsNothing() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let pane = store.sessions[0].tree.allPanes[0]
        let local = try #require(pane.activeTab)
        let tab = try openObserved(store)
        let window = makeKey(store)
        defer { store.unregisterNSWindow(window) }
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller)))
        store.noteRemoteInput(tabID: tab.id)
        pane.activeTabID = local.id
        demote(tab, name: nil)
        #expect(store.bellFeed.entries.isEmpty)
    }

    @Test func demotionWithNoKeyWindowRecordsNothing() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        store.keyWindowProvider = { nil }
        let tab = try openObserved(store)
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller)))
        store.noteRemoteInput(tabID: tab.id)
        demote(tab, name: "MacBook Pro")
        #expect(tab.remote?.glyphPulse == 1)
        #expect(store.bellFeed.entries.isEmpty)
    }

    @Test func remoteInputOnAnObserverPulsesItsChip() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let tab = try openObserved(store)
        let model = try #require(tab.remote)
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer)))
        store.noteRemoteInput(tabID: tab.id)
        #expect(model.glyphPulse == 1)
        #expect(store.bellFeed.entries.isEmpty)
    }

    @Test func confirmedPasteIntoAnObserverPulsesItsChip() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let tab = try openObserved(store)
        let model = try #require(tab.remote)
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer)))
        #expect(AppStateStore.focusedTerminalTab(in: store.windows[0])?.id == tab.id)
        let saved = PasteDispatcher.sendText
        defer { PasteDispatcher.sendText = saved }
        var sent: [(UUID, String)] = []
        PasteDispatcher.sendText = { tab, text in sent.append((tab.id, text)) }

        PasteDispatcher.confirm(PendingPaste(text: "a\nb", tabID: tab.id), store: store)
        #expect(model.glyphPulse == 1)
        #expect(sent.map(\.0) == [tab.id])
    }

    @Test func directPasteIntoAnObserverPulsesItsChip() async throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        testDefaults.defaults.set(PasteStrictness.never.rawValue, forKey: SettingsPreference.pasteStrictnessKey)
        let tab = try openObserved(store)
        let model = try #require(tab.remote)
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer)))
        store.pasteRequests = PasteRequests(clipboard: FakeClipboard(text: "ls"), clock: TestClock())
        var sent: [(UUID, String)] = []
        store.pasteRequests.sendText = { tab, text in sent.append((tab.id, text)) }

        await awaitTaskBounded(PasteDispatcher.handlePasteRequest(store: store))
        #expect(sent.map(\.0) == [tab.id])
        #expect(model.glyphPulse == 1)
    }

    @Test func pasteIntoALocalTabNotesNothing() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let observer = try openObserved(store)
        let model = try #require(observer.remote)
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer)))
        let pane = store.sessions[0].tree.allPanes[0]
        let local = try #require(pane.tabs.first { !$0.isRemote })
        pane.activeTabID = local.id
        let saved = PasteDispatcher.sendText
        defer { PasteDispatcher.sendText = saved }
        var sent: [(UUID, String)] = []
        PasteDispatcher.sendText = { tab, text in sent.append((tab.id, text)) }

        PasteDispatcher.confirm(PendingPaste(text: "a\nb", tabID: local.id), store: store)
        #expect(sent.map(\.0) == [local.id])
        #expect(sent.map(\.1) == ["a\nb"])
        #expect(model.glyphPulse == 0)
        #expect(!testDefaults.defaults.bool(forKey: AppStateStore.readOnlyHintShownKey))
    }

    @Test func readOnlyHintShowsOnceEver() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let first = try #require(try openObserved(store).remote)
        let second = try #require(try openObserved(store).remote)
        for model in [first, second] {
            model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer)))
        }
        #expect(!testDefaults.defaults.bool(forKey: AppStateStore.readOnlyHintShownKey))
        store.noteRemoteInput(tabID: try #require(store.remoteTabs().first { $0.remote === first }).id)
        #expect(first.readOnlyHintVisible)
        #expect(testDefaults.defaults.bool(forKey: AppStateStore.readOnlyHintShownKey))
        store.noteRemoteInput(tabID: try #require(store.remoteTabs().first { $0.remote === second }).id)
        #expect(second.glyphPulse == 1)
        #expect(!second.readOnlyHintVisible)
    }

    @Test func requestedWorkingDirectoryComesFromTheCreateRequestOrWhatIsKnown() throws {
        defer { testDefaults.tearDown() }
        let pane = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let created = try #require(pane.addRemoteTab(spec(.create(workingDirectory: "/srv/created", command: nil, labels: [:]))))
        #expect(created.remote?.requestedWorkingDirectory == "/srv/created")
        let attached = try #require(pane.addRemoteTab(spec()))
        #expect(attached.remote != nil)
        #expect(attached.remote?.requestedWorkingDirectory == nil)
        var known = spec()
        known.knownFolder = "/srv/known"
        #expect(try #require(pane.addRemoteTab(known)).remote?.requestedWorkingDirectory == "/srv/known")
    }
}

@MainActor
struct RemoteTabModelTests {
    private func snapshot(_ connection: RemoteConnectionState) -> RemoteTerminalSnapshot {
        RemoteTerminalSnapshot(terminalID: "t1", connection: connection)
    }

    private func model() -> RemoteTabModel {
        RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
    }

    private func report(_ folder: String?, title: String? = nil, connection: RemoteConnectionState = .live(.controller)) -> RemoteTerminalSnapshot {
        RemoteTerminalSnapshot(terminalID: "t1", connection: connection, metadata: TerminalMetadata(title: title, workingDirectory: folder))
    }

    @Test func workingDirectoryWaiterFiresOnceWhenMetadataReportsAFolder() {
        let model = model()
        var answers: [String?] = []
        _ = model.whenWorkingDirectoryKnown { answers.append($0) }
        model.apply(snapshot(.live(.controller)))
        #expect(answers.isEmpty)
        model.apply(report("/srv/repo"))
        model.apply(report("/srv/other"))
        #expect(answers == ["/srv/repo"])
        #expect(!model.hasWorkingDirectoryWaitersForTesting)
    }

    @Test func workingDirectoryWaiterWaitsForALiveStream() {
        let model = model()
        var answers: [String?] = []
        _ = model.whenWorkingDirectoryKnown { answers.append($0) }
        model.apply(report("/home/pi", connection: .connecting))
        #expect(answers.isEmpty, "a folder from a create reply comes before the stream can take typing")
        model.apply(report("/home/pi", connection: .live(.controller)))
        #expect(answers == ["/home/pi"])
    }

    @Test func workingDirectoryWaiterIgnoresMetadataWithoutAFolder() {
        let model = model()
        var answers: [String?] = []
        _ = model.whenWorkingDirectoryKnown { answers.append($0) }
        model.apply(report(nil, title: "zsh"))
        model.apply(report(""))
        #expect(answers.isEmpty)
        #expect(model.hasWorkingDirectoryWaitersForTesting)
    }

    @Test func workingDirectoryWaiterAnswersNilWhenTheTerminalEnds() {
        let model = model()
        var answers: [String?] = []
        _ = model.whenWorkingDirectoryKnown { answers.append($0) }
        model.apply(snapshot(.ended(exitCode: 0)))
        #expect(answers == [nil])
        #expect(!model.hasWorkingDirectoryWaitersForTesting)
    }

    /// A Git Status Pane that waits for this Tab's folder goes on after Try Again.
    @Test func workingDirectoryWaiterOutlivesAStopThatOffersTryAgain() {
        let model = model()
        var answers: [String?] = []
        _ = model.whenWorkingDirectoryKnown { answers.append($0) }
        model.apply(RemoteTerminalSnapshot(terminalID: nil, connection: .stopped(.createFailed(.belfry(.limit(.atCapacity))))))
        #expect(model.canRetry)
        #expect(answers.isEmpty)
        model.apply(report("/srv/repo"))
        #expect(answers == ["/srv/repo"])
    }

    @Test func cancelledWorkingDirectoryWaiterIsNotCalled() {
        let model = model()
        var answers: [String?] = []
        let token = model.whenWorkingDirectoryKnown { answers.append($0) }
        model.cancelWorkingDirectoryWait(token)
        #expect(!model.hasWorkingDirectoryWaitersForTesting)
        model.apply(report("/srv/repo"))
        #expect(answers.isEmpty)
    }

    @Test func stripWaitsTwoSecondsForReconnecting() async {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        model.apply(snapshot(.live(.controller)))
        model.apply(snapshot(.reconnecting(attempt: 1)))
        #expect(model.stripText == nil)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(1999)) == 0)
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        await model.stripTask?.value
        #expect(model.stripText == "Reconnecting to gordon\u{2026}")
        // A later attempt keeps it up.
        model.apply(snapshot(.reconnecting(attempt: 2)))
        #expect(model.stripText == "Reconnecting to gordon\u{2026}")
    }

    private func waiting(_ seconds: Int, _ reason: RemoteCreateWait.Reason = .rate) -> RemoteTerminalSnapshot {
        RemoteTerminalSnapshot(terminalID: nil, connection: .reconnecting(attempt: 0), createWait: RemoteCreateWait(reason: reason, seconds: seconds))
    }

    @Test(arguments: [(1, "in a few seconds"), (4, "in a few seconds"), (5, "in about 5 seconds"), (59, "in about 59 seconds"),
                      (60, "in about a minute"), (61, "in about 2 minutes"), (180, "in about 3 minutes")])
    func aWaitingTabSaysHowLong(seconds: Int, text: String) {
        let model = model()
        model.apply(waiting(seconds))
        #expect(model.stripText == "gordon starts only a few new terminals at a time. This one starts \(text).")
        #expect(model.statusLine == model.stripText)
        #expect(model.chipIndicator(title: "build").help == "build, on gordon, waiting to start")
        model.apply(waiting(seconds, .restarting))
        #expect(model.stripText == "gordon is restarting. This terminal starts as soon as it's back.")
    }

    @Test func theWaitShowsAtOnce() {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        model.apply(snapshot(.reconnecting(attempt: 0)))
        #expect(model.stripText == nil)
        model.apply(waiting(20))
        #expect(model.stripText?.contains("20 seconds") == true)
        model.apply(waiting(10))
        #expect(model.stripText?.contains("10 seconds") == true)
        #expect(!model.dimsScreen, "it has no last screen")
        model.apply(snapshot(.live(.controller)))
        #expect(model.createWait == nil && model.stripText == nil)
    }

    @Test func aWaitingTabOffersCloseAndNoTryAgain() {
        let model = model()
        model.apply(waiting(20))
        #expect(!model.canRetry)
        #expect(model.offers(gateOpen: true, canControlOnServer: true) == RemoteTabOffers())
        #expect(model.chipIndicator(title: "build").closeHelp == nil)
        model.apply(snapshot(.reconnecting(attempt: 1)))
        #expect(model.offers(gateOpen: true, canControlOnServer: true) == RemoteTabOffers(tryAgain: true, disconnect: true))
    }

    @Test func aTabThatOffersTryAgainHasNotGivenUp() {
        let model = model()
        var resolutions: [SlotResolution?] = []
        var ids: [String?] = []
        model.whenSlotResolved { resolutions.append($0) }
        _ = model.whenTerminalIDKnown { ids.append($0) }
        model.apply(RemoteTerminalSnapshot(terminalID: nil, connection: .stopped(.createFailed(.belfry(.limit(.atCapacity))))))
        #expect(model.canRetry && !model.hasGivenUp)
        #expect(model.stripText == "gordon can't start more terminals right now.")
        #expect(resolutions.isEmpty && ids.isEmpty)
        model.apply(RemoteTerminalSnapshot(terminalID: "t9", connection: .connecting, slotResolution: .created))
        #expect(resolutions == [.created] && ids == ["t9"])
    }

    @Test func theReconnectingStripSaysWhyTheServerRefuses() async {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        var refused = snapshot(.reconnecting(attempt: 1))
        refused.refusal = "too many observers"
        model.apply(refused)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(2)) == 1)
        await model.stripTask?.value
        let text = "gordon refused the connection (too many observers). Batty keeps trying."
        #expect(model.stripText == text)
        #expect(model.statusLine == text)
        model.apply(snapshot(.reconnecting(attempt: 2)))
        #expect(model.stripText == "Reconnecting to gordon\u{2026}")
    }

    @Test func stripShowsAtOnceWhenStopped() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        model.apply(snapshot(.stopped(.gone)))
        #expect(model.stripText == "This terminal no longer exists on gordon.")
        model.apply(snapshot(.ended(exitCode: 1)))
        #expect(model.stripText == "Ended on gordon (exit 1)")
    }

    @Test func theEndedStripSaysWhatIsMissing() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        var ended = snapshot(.ended(exitCode: 1))
        model.apply(ended)
        for (output, text) in [
            (RemoteEndedOutput.partial, "Ended on gordon (exit 1). Some output was missed while disconnected."),
            (.unavailable, "Ended on gordon (exit 1). Its last output couldn't be loaded. It is still on gordon."),
            (.gone, "Ended on gordon (exit 1). Its last output couldn't be loaded."),
            (.complete, "Ended on gordon (exit 1)"),
        ] {
            ended.endedOutput = output
            model.apply(ended)
            #expect(model.stripText == text)
            #expect(model.statusLine == text)
        }
        // A refused Forget has the last word.
        let refusal = GatewayCallError.belfry(.http(status: 403, message: "not yours"))
        ended.endedOutput = .partial
        ended.forgetError = refusal
        model.apply(ended)
        #expect(model.stripText == RemoteTerminalError(refusal, operation: .forget, serverName: "gordon").message)
    }

    @Test func stripNamesTheReleaseAtOnce() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        model.apply(snapshot(.stopped(.released)))
        #expect(model.stripText == RemoteTerminalListStrings.releasedStrip(server: "gordon"))
    }

    @Test func releasedChipIsNotAWarningAndSaysReleased() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        model.apply(snapshot(.stopped(.released)))
        let chip = model.chipIndicator(title: "zsh")
        #expect(chip.tint == .secondary)
        #expect(chip.help.contains(RemoteTerminalListStrings.releasedChipState))
        #expect(chip.closeHelp != nil)
    }

    @Test func displacedStripAndChipSayControlWasTaken() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        model.apply(snapshot(.stopped(.displaced)))
        #expect(model.stripText == RemoteTerminalListStrings.displacedStrip(server: "gordon"))
        #expect(model.stripText?.contains("Another client took control") == true)
        let chip = model.chipIndicator(title: "zsh")
        #expect(chip.tint == .secondary)
        #expect(chip.help.contains(RemoteTerminalListStrings.displacedChipState))
        #expect(chip.closeHelp != nil)
        #expect(RemoteTabControl.canRetry(.stopped(.displaced)))
        #expect(RemoteTabControl.retryTitle(.stopped(.displaced)) == RemoteTerminalListStrings.reconnect)
    }

    @Test func stripClearsWhenLive() async {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        model.apply(snapshot(.reconnecting(attempt: 1)))
        #expect(await clock.waitForSleepers(1))
        model.apply(snapshot(.live(.observer)))
        #expect(model.stripText == nil)
        // The pending strip was cancelled with it.
        #expect(clock.pendingCount == 0)
        #expect(model.chipIndicator(title: "zsh").systemImage == "eye")
        #expect(model.statusLine == "Observing on gordon")
    }

    @Test func statusLineNamesTheDeviceThatStartedAnObservedSlot() {
        let model = model()
        var observing = snapshot(.live(.observer))
        observing.observedSlot = ObservedSlot(origin: .device(name: "MacBook Pro"), projectID: "p", slot: "0.0")
        model.apply(observing)
        #expect(model.observedSlot?.origin == .device(name: "MacBook Pro"))
        #expect(model.statusLine == "Observing · started from MacBook Pro")
    }

    @Test func statusLineNamesTheServerWhenTheCreatorIsUnknown() {
        let model = model()
        var observing = snapshot(.live(.observer))
        observing.observedSlot = ObservedSlot(origin: .server, projectID: "p", slot: "0.0")
        model.apply(observing)
        #expect(model.statusLine == "Observing · started on gordon")
    }

    @Test func statusLineShowsAFailedStartMyOwnWhileObservingAgain() {
        let model = model()
        var refused: [String] = []
        model.onCreateRefused = { refused.append($0.pin) }
        let error = GatewayCallError.belfry(.http(status: 409, message: "not permitted: this device may not create terminals"))
        var observing = snapshot(.live(.observer))
        observing.observedSlot = ObservedSlot(origin: .device(name: "MacBook Pro"), projectID: "p", slot: "0.0")
        observing.startOwnError = error
        model.apply(observing)
        #expect(model.statusLine == RemoteTerminalError(error, operation: .create, serverName: "gordon").message)
        #expect(model.statusLine == "gordon doesn't let this Mac create terminals.")
        #expect(refused == ["aa"])
    }

    @Test func olderSnapshotIsIgnored() {
        let model = model()
        var newer = snapshot(.live(.observer))
        newer.sequence = 5
        var older = snapshot(.live(.controller))
        older.sequence = 4
        model.apply(newer)
        model.apply(older)
        #expect(model.connection == .live(.observer))
        var next = snapshot(.reconnecting(attempt: 1))
        next.sequence = 6
        model.apply(next)
        #expect(model.connection == .reconnecting(attempt: 1))
    }

    private func observing(_ control: RemoteControlInfo?) -> RemoteTerminalSnapshot {
        var snapshot = snapshot(.live(.observer))
        snapshot.control = control
        return snapshot
    }

    @Test func statusLineNamesTheController() {
        let model = model()
        model.apply(observing(RemoteControlInfo(controllerName: "belfry attach", heldByThisMac: false, creatorIsMine: true, creatorOnlyByOther: false)))
        #expect(model.statusLine == "Observing · belfry attach in control")
    }

    @Test func statusLineSaysNoOneInControl() {
        let model = model()
        model.apply(observing(RemoteControlInfo(controllerName: nil, heldByThisMac: false, creatorIsMine: true, creatorOnlyByOther: false)))
        #expect(model.statusLine == "Observing · no one in control")
    }

    @Test func statusLineSaysAnotherTabHereIsInControl() {
        let model = model()
        model.apply(observing(RemoteControlInfo(controllerName: "Mac", heldByThisMac: true, creatorIsMine: true, creatorOnlyByOther: false)))
        #expect(model.statusLine == "Observing · another Tab here in control")
    }

    @Test func statusLineShowsAFailedTakeControlWhileObserving() {
        let model = model()
        var snapshot = observing(nil)
        snapshot.takeControlError = .refused("not permitted")
        model.apply(snapshot)
        #expect(model.statusLine == "gordon refused control: not permitted")
    }

    @Test func statusLineForAControllerSaysYouControl() {
        let model = model()
        model.apply(snapshot(.live(.controller)))
        #expect(model.statusLine == "On gordon · you control")
    }

    // MARK: - Read-only cue and demotion (#0844)

    private func observerModel(_ clock: TestClock) -> (RemoteTabModel, Counter) {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        let announcements = Counter()
        model.announceReadOnly = { announcements.count += 1 }
        model.apply(snapshot(.live(.observer)))
        return (model, announcements)
    }

    final class Counter { var count = 0 }

    @Test func refusedInputPulsesOncePerBurst() async {
        let clock = TestClock()
        let (model, announcements) = observerModel(clock)
        for _ in 0..<3 { model.noteUserInput { false } }
        #expect(model.glyphPulse == 1)
        #expect(announcements.count == 1)
        #expect(await clock.waitForSleepers(1))
        let burst = model.burstTask
        #expect(await clock.advance(by: .seconds(3)) == 1)
        await burst?.value
        model.noteUserInput { false }
        #expect(model.glyphPulse == 2)
        #expect(announcements.count == 2)
    }

    @Test func steadyInputKeepsOneBurstOpen() async {
        let clock = TestClock()
        let (model, _) = observerModel(clock)
        for _ in 0..<4 {
            model.noteUserInput { false }
            #expect(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: .seconds(2)) == 0)
        }
        #expect(model.glyphPulse == 1)
    }

    @Test func refusedInputOnAControllerGivesNoCue() {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        model.apply(snapshot(.live(.controller)))
        var asked = false
        model.noteUserInput { asked = true; return true }
        #expect(model.glyphPulse == 0)
        #expect(!model.readOnlyHintVisible)
        #expect(!asked)
        #expect(model.lastInputAt != nil)
        #expect(clock.pendingCount == 0)
    }

    @Test func readOnlyHintHidesAfterFourSeconds() async {
        let clock = TestClock()
        let (model, _) = observerModel(clock)
        model.noteUserInput { true }
        #expect(model.readOnlyHintVisible)
        #expect(await clock.waitForSleepers(2))
        let hint = model.hintTask
        #expect(await clock.advance(by: .seconds(3)) == 1)
        #expect(model.readOnlyHintVisible)
        #expect(await clock.advance(by: .seconds(1)) == 1)
        await hint?.value
        #expect(!model.readOnlyHintVisible)
    }

    private func demoted(_ name: String?, sequence: Int = 1) -> RemoteTerminalSnapshot {
        var snapshot = snapshot(.live(.observer))
        snapshot.demotion = RemoteDemotion(sequence: sequence, controllerName: name)
        return snapshot
    }

    @Test func demotionPulsesTheGlyphOnce() {
        let model = model()
        model.apply(snapshot(.live(.controller)))
        model.apply(demoted("MacBook Pro"))
        model.apply(demoted("MacBook Pro"))
        #expect(model.glyphPulse == 1)
        #expect(model.chipIndicator(title: "zsh").systemImage == "eye")
        model.apply(demoted(nil, sequence: 2))
        #expect(model.glyphPulse == 2)
    }

    @Test func observeOnlyIsNotADemotion() {
        let model = model()
        model.apply(snapshot(.live(.controller)))
        model.apply(snapshot(.live(.observer)))
        #expect(model.glyphPulse == 0)
    }

    @Test func demotionAfterARecentKeyAsksForABellRow() async {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        var asked: [String?] = []
        model.onDemotionWhileTyping = { asked.append($0) }
        model.apply(snapshot(.live(.controller)))
        model.noteUserInput { false }
        _ = await clock.advance(by: .seconds(9))
        model.apply(demoted("MacBook Pro"))
        #expect(asked == ["MacBook Pro"])
    }

    @Test func demotionWithoutARecentKeyAsksForNothing() async {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        var asked: [String?] = []
        model.onDemotionWhileTyping = { asked.append($0) }
        model.apply(snapshot(.live(.controller)))
        model.noteUserInput { false }
        _ = await clock.advance(by: .seconds(11))
        model.apply(demoted("MacBook Pro"))
        #expect(asked.isEmpty)
        #expect(model.glyphPulse == 1)
    }

    @Test func terminalIDWaiterFiresOnApply() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        var answers: [String?] = []
        _ = model.whenTerminalIDKnown { answers.append($0) }
        model.apply(RemoteTerminalSnapshot(terminalID: nil, connection: .connecting))
        #expect(answers.isEmpty)
        model.apply(RemoteTerminalSnapshot(terminalID: "t9", connection: .connecting))
        #expect(answers == ["t9"])
        model.apply(RemoteTerminalSnapshot(terminalID: "t9", connection: .live(.controller)))
        #expect(answers == ["t9"])
    }

    @Test func terminalIDWaiterFiresNilWhenStopped() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        var answers: [String?] = []
        _ = model.whenTerminalIDKnown { answers.append($0) }
        model.apply(RemoteTerminalSnapshot(terminalID: nil, connection: .stopped(.gone)))
        #expect(answers == [nil])
        #expect(model.hasStoppedOrEnded)
    }

    @Test func cancelledTerminalIDWaiterDoesNotFire() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        var answers: [String?] = []
        let token = model.whenTerminalIDKnown { answers.append($0) }
        model.cancelTerminalIDWait(token)
        model.apply(RemoteTerminalSnapshot(terminalID: "t9", connection: .connecting))
        #expect(answers.isEmpty)
    }

    @Test func unreachableStripShowsAtOnceAndNamesTheServer() {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        model.apply(snapshot(.reconnecting(attempt: 1)))
        model.apply(snapshot(.unreachable))
        #expect(model.stripText == "gordon isn't reachable on this network. Batty will reconnect when the network changes or gordon is back.")
        #expect(model.statusLine == model.stripText)
        #expect(clock.pendingCount == 0)
    }

    @Test func theStripNamesTheTrustProblem() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        let text = "Batty couldn't make a trusted connection to gordon. It may have a new key, or it may no longer have this Mac paired."
        var untrusted = snapshot(.unreachable)
        untrusted.trouble = .untrusted(RemoteTerminalBridgeTests.otherKeyError)
        model.apply(untrusted)
        #expect(model.stripText == text)
        #expect(model.statusLine == text)
        #expect(model.offers(gateOpen: true, canControlOnServer: true).remedy == .openSettings)
        // Offline now: the connection stays as it was, and only the reason goes.
        model.apply(snapshot(.unreachable))
        #expect(model.stripText == RemoteTabStatusText.strip(.unreachable, server: "gordon"))
        #expect(model.offers(gateOpen: true, canControlOnServer: true).remedy == nil)
    }

    /// The server refused this Mac's certificate (#1290).
    @Test func theStripSaysNotPaired() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        var refused = snapshot(.unreachable)
        refused.trouble = .untrusted(GatewayCallCodingFixtures.deviceRefused())
        model.apply(refused)
        #expect(model.stripText == "This Mac isn't paired with gordon.")
        #expect(model.statusLine == model.stripText)
        #expect(model.offers(gateOpen: true, canControlOnServer: true).remedy == .openSettings)
        #expect(model.canRetry)
    }

    @Test func unreachableOffersTryAgain() {
        let model = model()
        model.apply(snapshot(.unreachable))
        #expect(model.canRetry)
    }

    @Test func unreachableGlyphIsNetworkSlash() {
        let model = model()
        model.apply(snapshot(.unreachable))
        #expect(model.chipIndicator(title: "zsh").systemImage == "network.slash")
        #expect(!model.chipIndicator(title: "zsh").dimmed)
    }

    @Test func missedOutputShowsInTheStripThenClears() async {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        model.apply(snapshot(.reconnecting(attempt: 1)))
        var live = snapshot(.live(.controller))
        live.missedOutput = RemoteMissedOutput(sequence: 1, droppedBytes: 4096)
        model.apply(live)
        #expect(model.stripText == "Some output was missed while disconnected.")
        // The same report again doesn't show it again.
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: RemoteTabModel.reconnectNoticeDuration) == 1)
        await model.stripTask?.value
        #expect(model.stripText == nil)
        model.apply(live)
        #expect(model.stripText == nil)
    }

    private func reconnectedModel(lost: Int?, missed: Int?) -> (RemoteTabModel, TestClock, RemoteTerminalSnapshot) {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        model.apply(snapshot(.reconnecting(attempt: 1)))
        var live = snapshot(.live(.controller))
        live.lostInput = lost.map(RemoteLostInput.init)
        live.missedOutput = missed.map { RemoteMissedOutput(sequence: $0, droppedBytes: 4096) }
        model.apply(live)
        return (model, clock, live)
    }

    @Test func lostInputShowsInTheStripThenClears() async {
        let (model, clock, live) = reconnectedModel(lost: 1, missed: nil)
        #expect(model.stripText == "Some of what you typed may not have reached gordon.")
        #expect(!model.dimsScreen)
        model.updateServerName("gordon-2")
        #expect(model.stripText == "Some of what you typed may not have reached gordon-2.")
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: RemoteTabModel.reconnectNoticeDuration) == 1)
        await model.stripTask?.value
        #expect(model.stripText == nil)
        // The same report again doesn't show it again.
        model.apply(live)
        #expect(model.stripText == nil)
    }

    /// #1272
    @Test func aReturnThatWasKeptBackSaysWhatToDo() {
        var (model, _, live) = reconnectedModel(lost: 1, missed: nil)
        live.lostInput = RemoteLostInput(sequence: 2)
        live.lostInput?.keptReturn = true
        model.apply(live)
        #expect(model.stripText == "Some of what you typed may not have reached gordon. Check the line, then press Return again.")
    }

    @Test func lostInputAndMissedOutputShareOneStrip() {
        let (model, _, _) = reconnectedModel(lost: 1, missed: 1)
        #expect(model.stripText == "Some of what you typed may not have reached gordon. Some output was missed while disconnected.")
    }

    @Test func lostInputKnownLaterJoinsMissedOutput() {
        var (model, _, live) = reconnectedModel(lost: nil, missed: 1)
        #expect(model.stripText == "Some output was missed while disconnected.")
        live.lostInput = RemoteLostInput(sequence: 1)
        model.apply(live)
        #expect(model.stripText == "Some of what you typed may not have reached gordon. Some output was missed while disconnected.")
    }

    @Test func typingWhileReconnectingShowsTheStripAtOnce() async {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        model.apply(snapshot(.live(.controller)))
        model.apply(snapshot(.reconnecting(attempt: 1)))
        #expect(model.stripText == nil)
        let waiting = model.stripTask
        model.noteUserInput { false }
        #expect(model.stripText == RemoteTabStatusText.strip(.reconnecting(attempt: 1), server: "gordon"))
        #expect(model.dimsScreen)
        #expect(waiting?.isCancelled == true)
        model.apply(snapshot(.live(.controller)))
        #expect(model.stripText == nil)
        #expect(!model.dimsScreen)
    }

    @Test func aQuickReconnectWithoutTypingShowsNothing() {
        let (model, _, _) = reconnectedModel(lost: nil, missed: nil)
        #expect(model.stripText == nil)
        #expect(!model.dimsScreen)
    }

    final class DimLog { var values: [Bool] = [] }

    @Test func dimsScreenAfterStripDelayWhileReconnecting() async {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        let log = DimLog()
        model.onDimsScreenChange = { log.values.append($0) }
        model.apply(snapshot(.live(.controller)))
        model.apply(snapshot(.reconnecting(attempt: 1)))
        #expect(!model.dimsScreen)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: RemoteTabModel.stripDelay) == 1)
        await model.stripTask?.value
        #expect(model.dimsScreen)
        #expect(log.values == [true])
    }

    @Test func dimsScreenClearsWhenLive() async {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        let log = DimLog()
        model.onDimsScreenChange = { log.values.append($0) }
        model.apply(snapshot(.live(.controller)))
        model.apply(snapshot(.unreachable))
        #expect(model.dimsScreen)
        model.apply(snapshot(.live(.controller)))
        #expect(!model.dimsScreen)
        #expect(model.stripText == nil)
        #expect(log.values == [true, false])
    }

    @Test func quickReconnectNeverDims() async {
        let clock = TestClock()
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
        let log = DimLog()
        model.onDimsScreenChange = { log.values.append($0) }
        model.apply(snapshot(.live(.controller)))
        model.apply(snapshot(.reconnecting(attempt: 1)))
        #expect(await clock.waitForSleepers(1))
        model.apply(snapshot(.live(.controller)))
        #expect(clock.pendingCount == 0)
        #expect(!model.dimsScreen)
        #expect(log.values.isEmpty)
    }

    @Test func endedDoesNotDim() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        model.apply(snapshot(.live(.controller)))
        model.apply(snapshot(.ended(exitCode: 0)))
        #expect(!model.dimsScreen)
        let gone = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        gone.apply(snapshot(.stopped(.gone)))
        #expect(gone.dimsScreen)
    }
}

@MainActor
struct RemoteTabLocalNetworkHintTests {
    static let hint = RemoteLocalNetworkHint(host: "gordon.local", suggestsTailscale: false)

    private func snapshot(_ connection: RemoteConnectionState) -> RemoteTerminalSnapshot {
        RemoteTerminalSnapshot(terminalID: "t1", connection: connection)
    }

    @Test func unreachableStripExplainsTheServersLocalOnlyAddress() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock(),
                                   localNetworkHint: { $0 == "aa" ? Self.hint : nil })
        model.apply(snapshot(.reconnecting(attempt: 1)))
        model.apply(snapshot(.unreachable))
        let parked = "gordon isn't reachable on this network. Its address, gordon.local, works only on the same local network. Batty will reconnect when the network changes or gordon is back."
        #expect(model.stripText == parked)
        #expect(model.statusLine == parked)
    }

    @Test func liveTabDoesNotAskForAHint() {
        var asks = 0
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock(),
                                   localNetworkHint: { _ in asks += 1; return Self.hint })
        model.apply(snapshot(.connecting))
        model.apply(snapshot(.live(.controller)))
        #expect(asks == 0)
        model.apply(snapshot(.unreachable))
        #expect(asks == 1)
    }
}
