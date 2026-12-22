// AppStateStoreReadFromTests.swift

@testable import BattyKit
import Foundation
import GatewayProtocol
import Observation
import Testing

/// View content that only records its source and lifecycle; no sampler or
/// subscription starts.
@MainActor
final class SourceRecordingContent: PaneContentLifecycle {
    let kind: PaneContentKind
    let source: PaneSource
    private let controller = PaneLifecycleController()

    init(kind: PaneContentKind, source: PaneSource) {
        self.kind = kind
        self.source = source
    }

    var lifecyclePhase: PaneLifecyclePhase { controller.phase }
    func setUp(visible: Bool) { controller.apply(.setUp(visible: visible)) }
    func setVisible(_ visible: Bool) { controller.apply(visible ? .show : .hide) }
    func tearDown() { controller.apply(.tearDown) }
}

@MainActor
final class ContentFactoryRecorder {
    private(set) var built: [SourceRecordingContent] = []

    func make(_ kind: PaneContentKind, _ source: PaneSource) -> (any PaneContentLifecycle)? {
        let content = SourceRecordingContent(kind: kind, source: source)
        built.append(content)
        return content
    }
}

@MainActor
struct AppStateStoreReadFromTests {
    static let gordon = GatewayPairedServer(pin: "aa11", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")
    static let gordonRef = RemoteServerRef(pin: "aa11", name: "gordon")

    private final class Fixture {
        let testDefaults = TestDefaults()
        let store: AppStateStore
        let calls = FakeGatewayCalls()
        let recorder = ContentFactoryRecorder()
        let terminal: PaneRuntime
        let metrics: PaneRuntime
        /// A local Process Status following `terminal`'s Tab, only with
        /// `withProcessStatus`.
        let process: PaneRuntime?

        init(remoteFlags: Bool = true, optIn: Bool = true, servers: [GatewayPairedServer] = [AppStateStoreReadFromTests.gordon], connected: Bool = false,
             withProcessStatus: Bool = false) {
            let defaults = testDefaults.defaults
            defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
            let flags = FeatureFlags(sharedProjectImages: false, remoteTerminals: remoteFlags, remoteViews: remoteFlags)
            terminal = PaneRuntime(tabs: [TabRuntime(workingDirectory: NSHomeDirectory(), hostBridgeFactory: .disabled)])
            let recorder = self.recorder
            metrics = PaneRuntime(kind: .systemMetrics, isSessionSelected: true) { recorder.make($0, .thisMac) }
            let right: SplitTreeNode
            if withProcessStatus {
                let terminal = terminal
                let process = PaneRuntime(kind: .processStatus, isSessionSelected: false) { _ in
                    ProcessStatusPaneContent(target: .followingTab(terminal.activeTabID), tabLookup: { [weak terminal] id in terminal?.tabs.first { $0.id == id } })
                }
                self.process = process
                right = .split(id: UUID(), direction: .vertical, ratio: SplitRatio(0.5), left: .leaf(metrics), right: .leaf(process))
            } else {
                process = nil
                right = .leaf(metrics)
            }
            let tree = SplitTree(root: .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: .leaf(terminal), right: right))
            store = AppStateStore(sessions: [SessionRuntime(tree: tree)], preferences: defaults, featureFlags: flags)
            store.isBattyActiveProvider = { false }
            let status: GatewayClient.Status = connected ? RemoteServerDirectoryTests.connected : .disabled
            let directory = RemoteServerDirectory(calls: calls, awaitConnected: { status }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults, clock: TestClock())
            directory.replace(with: servers)
            store.remoteServerDirectory = directory
        }

        var session: SessionRuntime { store.sessions[0] }

        func tearDown() {
            session.tree.allPanes.forEach { $0.content?.tearDown() }
            testDefaults.tearDown()
        }
    }

    // MARK: - Read from

    @Test(arguments: [(false, true, true), (true, false, true), (true, true, false)])
    func readFromAServerIsRefusedWithTheGateClosed(flags: Bool, optIn: Bool, paired: Bool) {
        let f = Fixture(remoteFlags: flags, optIn: optIn, servers: paired ? [Self.gordon] : [])
        defer { f.tearDown() }
        let before = f.metrics.content
        #expect(f.metrics.source == .thisMac)

        #expect(!f.store.readFrom(paneID: f.metrics.id, source: .server(Self.gordonRef), contentFactory: f.recorder.make))

        #expect(f.metrics.source == .thisMac)
        #expect(f.metrics.content === before)
        #expect(before?.lifecyclePhase == .active)
    }

    @Test func readFromAServerWithTheGateOpenSwitches() {
        let f = Fixture()
        defer { f.tearDown() }
        #expect(f.store.readFrom(paneID: f.metrics.id, source: .server(Self.gordonRef), contentFactory: f.recorder.make))
        #expect(f.metrics.source == .server(Self.gordonRef))
        #expect((f.metrics.content as? SourceRecordingContent)?.source == .server(Self.gordonRef))
    }

    @Test func readFromThisMacIsAllowedWithTheGateClosed() {
        let f = Fixture(optIn: false)
        defer { f.tearDown() }
        #expect(f.metrics.readFrom(.server(Self.gordonRef), contentFactory: f.recorder.make))

        #expect(f.store.readFrom(paneID: f.metrics.id, source: .thisMac, contentFactory: f.recorder.make))

        #expect(f.metrics.source == .thisMac)
        #expect((f.metrics.content as? SourceRecordingContent)?.source == .thisMac)
    }

    @Test func readFromATerminalPaneDoesNothing() {
        let f = Fixture()
        defer { f.tearDown() }
        #expect(!f.store.readFrom(paneID: f.terminal.id, source: .server(Self.gordonRef), contentFactory: f.recorder.make))
        #expect(f.terminal.source == .thisMac)
    }

    // MARK: - Read from a Process Status (#0899)

    private func remoteSpec() -> RemoteTabSpec {
        RemoteTabSpec(server: Self.gordonRef, request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())
    }

    @Test func readFromSwitchesAProcessStatusToTheServersMostRecentTerminal() throws {
        let f = Fixture(withProcessStatus: true)
        defer { f.tearDown() }
        let process = try #require(f.process)
        let old = try #require(process.content as? ProcessStatusPaneContent)
        let remoteTab = try #require(f.terminal.addRemoteTab(remoteSpec()))
        f.session.tree.focusedPaneID = f.terminal.id

        #expect(f.store.readFrom(paneID: process.id, source: .server(Self.gordonRef)))

        #expect(old.lifecyclePhase == .tornDown)
        #expect(process.source == .server(Self.gordonRef))
        let new = try #require(process.content as? ProcessStatusPaneContent)
        #expect(new.server == Self.gordonRef)
        #expect(new.target == .followingTab(remoteTab.id))
    }

    @Test func readFromAProcessStatusToAServerWithNoTerminalShowsThePicker() throws {
        let f = Fixture(withProcessStatus: true)
        defer { f.tearDown() }
        let process = try #require(f.process)

        #expect(f.store.readFrom(paneID: process.id, source: .server(Self.gordonRef)))

        let new = try #require(process.content as? ProcessStatusPaneContent)
        #expect(new.server == Self.gordonRef)
        #expect(new.target == nil)
        #expect(new.hasNoSelection)
    }

    @Test func readFromAProcessStatusBackToThisMacFollowsTheLocalTerminal() throws {
        let f = Fixture(withProcessStatus: true)
        defer { f.tearDown() }
        let process = try #require(f.process)
        #expect(f.store.readFrom(paneID: process.id, source: .server(Self.gordonRef)))
        let remote = try #require(process.content as? ProcessStatusPaneContent)
        #expect(remote.target == nil)

        #expect(f.store.readFrom(paneID: process.id, source: .thisMac))

        #expect(remote.lifecyclePhase == .tornDown)
        #expect(process.source == .thisMac)
        let local = try #require(process.content as? ProcessStatusPaneContent)
        #expect(local.server == nil)
        #expect(local.target == .followingTab(f.terminal.activeTabID))
    }

    @Test func readFromADevServerProcessStatusIsRefused() throws {
        let f = Fixture(withProcessStatus: true)
        defer { f.tearDown() }
        let process = try #require(f.process)
        let old = try #require(process.content as? ProcessStatusPaneContent)
        #expect(old.target == .followingTab(f.terminal.activeTabID))
        let entry = ServerEntry(port: 52_201, backend: ExternalProcessServerBackend(), clock: TestClock(), scanner: FakePortScanner(),
                                probe: FakeHTTPProbe(), opener: { _ in }, startsBackendOnSetUp: false)
        f.store.servers.register(entry)
        defer { entry.tearDown() }
        entry.processStatusPaneID = process.id
        #expect(f.store.isDevServerProcessStatusPane(process.id))

        #expect(!f.store.readFrom(paneID: process.id, source: .server(Self.gordonRef)))

        #expect(process.source == .thisMac)
        #expect(process.content === old)
        #expect(old.lifecyclePhase != .tornDown)
    }

    @Test func readFromAProcessStatusToAServerIsRefusedWithTheGateClosed() throws {
        let f = Fixture(optIn: false, withProcessStatus: true)
        defer { f.tearDown() }
        let process = try #require(f.process)
        let old = process.content

        #expect(!f.store.readFrom(paneID: process.id, source: .server(Self.gordonRef)))

        #expect(process.source == .thisMac)
        #expect(process.content === old)
    }

    @Test func paneSplitWithAServerStillBuildsAServerProcessStatus() throws {
        let f = Fixture()
        defer { f.tearDown() }
        let source = PaneSource.server(Self.gordonRef)
        let id = try #require(f.store.splitPane(id: f.terminal.id, direction: .horizontal, kind: .processStatus, source: source))
        let pane = try #require(f.session.tree.allPanes.first { $0.id == id })
        #expect(pane.source == source)
        let content = try #require(pane.content as? ProcessStatusPaneContent)
        #expect(content.server == Self.gordonRef)
        #expect(content.target == nil)
    }

    // MARK: - Split with a source

    @Test func splitWithAServerSourceBuildsAServerPane() throws {
        let f = Fixture()
        defer { f.tearDown() }
        let source = PaneSource.server(Self.gordonRef)
        let idSplit = f.store.splitPane(id: f.terminal.id, direction: .horizontal, kind: .systemMetrics, contentFactory: { f.recorder.make($0, source) }, source: source)
        let id = try #require(idSplit)
        let pane = try #require(f.session.tree.allPanes.first { $0.id == id })
        #expect(pane.source == source)
        #expect(pane.kind == .systemMetrics)
        #expect((pane.content as? SourceRecordingContent)?.source == source)
    }

    @Test func serverSourceWithoutAFactoryBuildsThroughMakeContent() throws {
        let f = Fixture()
        defer { f.tearDown() }
        let source = PaneSource.server(Self.gordonRef)
        let id = try #require(f.store.splitPane(id: f.terminal.id, direction: .horizontal, kind: .gitStatus, path: "src/app", source: source))
        let pane = try #require(f.session.tree.allPanes.first { $0.id == id })
        #expect(pane.source == source)
        // `--path` is the server's, as typed: never resolved on this Mac.
        let content = try #require(pane.content as? GitStatusPaneContent)
        #expect(content.server == Self.gordonRef)
        #expect(content.directoryPath == "src/app")
    }

    @Test func explicitServerSourceWinsOverInheritedSource() throws {
        let f = Fixture()
        defer { f.tearDown() }
        let source = PaneSource.server(Self.gordonRef)
        // A Git Status split from a local terminal would otherwise watch the
        // terminal's folder on this Mac.
        let id = try #require(f.store.splitPane(id: f.terminal.id, direction: .vertical, kind: .gitStatus, source: source))
        let pane = try #require(f.session.tree.allPanes.first { $0.id == id })
        #expect(pane.source == source)
        let content = try #require(pane.content as? GitStatusPaneContent)
        #expect(content.server == Self.gordonRef)
        #expect(content.directoryPath == "~")
    }

    @Test func uniqueMatchesKindAndSource() throws {
        let f = Fixture()
        defer { f.tearDown() }
        let source = PaneSource.server(Self.gordonRef)
        let remoteIDSplit = f.store.splitPane(id: f.terminal.id, direction: .horizontal, kind: .systemMetrics, contentFactory: { f.recorder.make($0, source) }, source: source)
        let remoteID = try #require(remoteIDSplit)

        #expect(f.store.findUniquePane(paneID: f.terminal.id, kind: .systemMetrics) == f.metrics.id)
        #expect(f.store.findUniquePane(paneID: f.terminal.id, kind: .systemMetrics, source: source) == remoteID)
        #expect(f.store.findUniquePane(paneID: f.terminal.id, kind: .systemMetrics, source: .server(RemoteServerRef(pin: "zz", name: "joe"))) == nil)

        _ = f.session.tree.removePane(id: f.metrics.id)
        #expect(f.store.findUniquePane(paneID: f.terminal.id, kind: .systemMetrics) == nil, "a plain --unique never finds a server Pane")
    }

    // MARK: - Resolving --server

    @Test func resolveViewServerMatchesAPairedServer() async {
        let f = Fixture()
        defer { f.tearDown() }
        #expect(await f.store.resolveViewServer(named: "GORDON") == .success(Self.gordonRef))
        #expect(await f.store.resolveViewServer(named: "nope") == .failure(ViewServerRefusal(message: #"no paired server named "nope" (paired: gordon)"#)))
    }

    @Test func resolveViewServerMatchesByHostnameAndPinPrefix() async {
        let address = GatewayServerAddress(kind: .tailnet, host: "gordon.tail1234.ts.net", port: 7443)
        let server = GatewayPairedServer(pin: "aa11bb22cc33dd44", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [address], lastWorkingAddress: nil, shortName: "gordon")
        let f = Fixture(servers: [server])
        defer { f.tearDown() }
        let ref = RemoteServerRef(pin: "aa11bb22cc33dd44", name: "gordon")
        #expect(await f.store.resolveViewServer(named: "Gordon.Tail1234.ts.net") == .success(ref))
        #expect(await f.store.resolveViewServer(named: "aa11bb22") == .success(ref))
    }

    @Test func resolveViewServerSaysWhyTheGateIsClosed() async {
        let off = Fixture(remoteFlags: false)
        defer { off.tearDown() }
        #expect(await off.store.resolveViewServer(named: "gordon") == .failure(ViewServerRefusal(message: "--server isn't available in this build")))

        let optOut = Fixture(optIn: false)
        defer { optOut.tearDown() }
        #expect(await optOut.store.resolveViewServer(named: "gordon") == .failure(ViewServerRefusal(message: "Remote Terminals is off; turn it on in Settings › Advanced › Remote Terminals (Preview)")))
        #expect(optOut.calls.calls.isEmpty)
    }

    @Test func resolveViewServerReloadsAnEmptyDirectoryOnce() async {
        let f = Fixture(servers: [], connected: true)
        defer { f.tearDown() }
        f.calls.answer("servers", with: .success(.servers([Self.gordon])))

        #expect(await f.store.resolveViewServer(named: "gordon") == .success(Self.gordonRef))
        #expect(f.calls.calls.filter { $0.kind == "servers" }.count == 1)

        #expect(await f.store.resolveViewServer(named: "gordon") == .success(Self.gordonRef))
        #expect(f.calls.calls.filter { $0.kind == "servers" }.count == 1, "a loaded list isn't reloaded")
    }

    @Test func resolveViewServerWithNoPairedServerSaysSo() async {
        let f = Fixture(servers: [], connected: true)
        defer { f.tearDown() }
        f.calls.answer("servers", with: .success(.servers([])))
        #expect(await f.store.resolveViewServer(named: "gordon") == .failure(ViewServerRefusal(message: "no paired servers; pair one in Settings › Advanced › Remote Terminals (Preview)")))
    }

    // MARK: - Save as Project

    @Test func readFromKeepsTheLogsPredicateAndLevel() throws {
        let settings = LogsStreamSettings(predicate: "subsystem == \"x\"", level: .info)
        let data = FakeRemoteData()
        let toServer = LogsPaneContent.switched(settings: settings, to: .server(Self.gordonRef), data: data)
        #expect(toServer.settings == settings)
        #expect(toServer.server == Self.gordonRef)
        let toMac = LogsPaneContent.switched(settings: settings, to: .thisMac, data: data)
        #expect(toMac.settings == settings)
        #expect(toMac.server == nil)
        #expect(LogsPaneContent.switched(settings: nil, to: .thisMac).settings.isPredicateBlank)

        // Through the store's own factory, a hidden server Logs Pane back to this Mac.
        let f = Fixture()
        defer { f.tearDown() }
        let source = PaneSource.server(Self.gordonRef)
        let split = f.store.splitPane(id: f.metrics.id, direction: .vertical, kind: .logs, contentFactory: { _ in
            LogsPaneContent(settings: settings, server: Self.gordonRef, data: data, capabilities: { _ in nil })
        }, source: source)
        let logsID = try #require(split)
        let pane = try #require(f.session.tree.allPanes.first { $0.id == logsID })
        pane.content?.setVisible(false)
        #expect(f.store.readFrom(paneID: logsID, source: .thisMac))
        let local = try #require(pane.content as? LogsPaneContent)
        #expect(local.server == nil)
        #expect(local.settings == settings)
        #expect(local.rows.isEmpty)
        #expect(pane.source == .thisMac)
    }

    @Test func projectCaptureLeavesOutAServerSourcePane() throws {
        let f = Fixture()
        defer { f.tearDown() }
        let source = PaneSource.server(Self.gordonRef)
        let remoteIDSplit = f.store.splitPane(id: f.metrics.id, direction: .vertical, kind: .systemMetrics, contentFactory: { f.recorder.make($0, source) }, source: source)
        let remoteID = try #require(remoteIDSplit)
        #expect(f.session.tree.allPanes.count == 3)

        let capture = SessionProjectCapture.capture(session: f.session, root: NSHomeDirectory(), gitDirectory: { _ in nil })

        #expect(capture.layout.root.panes.map(\.kind) == [.terminal, .systemMetrics])
        #expect(Set(capture.paneIDs.values) == [f.terminal.id, f.metrics.id])
        #expect(!capture.paneIDs.values.contains(remoteID))
    }

    @Test func projectCaptureOfASwitchedPaneLeavesItOut() {
        let f = Fixture()
        defer { f.tearDown() }
        #expect(f.store.readFrom(paneID: f.metrics.id, source: .server(Self.gordonRef), contentFactory: f.recorder.make))

        let capture = SessionProjectCapture.capture(session: f.session, root: NSHomeDirectory(), gitDirectory: { _ in nil })

        #expect(capture.layout.root.panes.map(\.kind) == [.terminal])
        #expect(Array(capture.paneIDs.values) == [f.terminal.id])
    }
}
