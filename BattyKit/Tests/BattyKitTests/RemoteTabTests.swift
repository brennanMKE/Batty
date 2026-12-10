// RemoteTabTests.swift

@testable import BattyKit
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
        let flags = FeatureFlags(sharedProjectImages: false, ptyHost: false, remoteTerminals: flag)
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
        #expect(QuitConfirmation.terminalCount(store: store) == QuitTerminalCount(open: 1, closing: 1))

        let remoteOnly = remoteOnlyPane()
        let other = makeStore(sessions: [SessionRuntime(tree: SplitTree(root: .leaf(remoteOnly)))])
        #expect(QuitConfirmation.terminalCount(store: other) == QuitTerminalCount(open: 0, closing: 0))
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

    @Test func newTabDoesNotInheritARemoteWorkingDirectory() throws {
        defer { testDefaults.tearDown() }
        let pane = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let remote = try #require(pane.addRemoteTab(spec()))
        remote.terminal.configuration.workingDirectory = "/srv/on-the-server"
        let added = pane.addTab(inheritingCWDFrom: remote)
        #expect(added.terminal.configuration.workingDirectory != "/srv/on-the-server")
        #expect(!added.isRemote)
    }

    @Test func requestedWorkingDirectoryComesFromTheCreateRequest() throws {
        defer { testDefaults.tearDown() }
        let pane = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let created = try #require(pane.addRemoteTab(spec(.create(workingDirectory: "/srv/created", command: nil, labels: [:]))))
        #expect(created.remote?.requestedWorkingDirectory == "/srv/created")
        let attached = try #require(pane.addRemoteTab(spec()))
        #expect(attached.remote != nil)
        #expect(attached.remote?.requestedWorkingDirectory == nil)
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

    @Test func stripShowsAtOnceWhenStopped() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        model.apply(snapshot(.stopped(.gone)))
        #expect(model.stripText == "This terminal no longer exists on gordon.")
        model.apply(snapshot(.ended(exitCode: 1)))
        #expect(model.stripText == "Ended on gordon (exit 1)")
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
        #expect(model.chipIndicator.systemImage == "eye")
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
}
