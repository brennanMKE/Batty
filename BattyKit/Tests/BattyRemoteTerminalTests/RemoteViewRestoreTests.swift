// RemoteViewRestoreTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A launch with saved view Panes that read a server (#0880), through
/// `AppStateStore.init` and the paired servers loading after it.
@MainActor
struct RemoteViewRestoreTests {
    private let testDefaults = TestDefaults()
    static let pin = "aa11bb22cc33dd44"

    private final class Fakes {
        let channel = FakeRemoteChannel()
        let data = FakeRemoteData()
        var requests: [RemoteTerminalRequest] = []
    }

    private func makeStore(_ snapshot: HostLayoutSnapshot, flag: Bool = true, optIn: Bool = true, fakes: Fakes) -> (AppStateStore, RemoteServerDirectory) {
        let defaults = testDefaults.defaults
        defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let flags = FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: flag)
        let store = AppStateStore(preferences: defaults, featureFlags: flags, layoutSnapshot: snapshot, remoteRestoreSpec: { server, request in
            fakes.requests.append(request)
            return RemoteTabSpec(server: server, request: request, channel: fakes.channel, clock: TestClock())
        }, remoteViewData: fakes.data)
        store.isBattyActiveProvider = { false }
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .unavailable("test") }, gateOn: { true }, localHostName: "MacBook", defaults: TestDefaults().defaults, clock: TestClock())
        store.remoteServerDirectory = directory
        return (store, directory)
    }

    private static func paired(_ pin: String = pin, shortName: String = "cameron") -> GatewayPairedServer {
        GatewayPairedServer(pin: pin, name: "Cameron's Mac Studio", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: shortName)
    }

    private static func session(_ layout: HostLayoutSnapshot.Node, id: UUID = UUID()) -> HostLayoutSnapshot.Session {
        HostLayoutSnapshot.Session(id: id, title: "S", titleOverride: false, colorIndex: 0, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: layout)
    }

    private static func view(_ kind: String, pin: String = pin) -> HostLayoutSnapshot.Pane {
        HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [], kind: HostLayoutSnapshot.remoteViewKind,
                                remoteView: HostLayoutSnapshot.RemoteView(serverPin: pin, kind: kind))
    }

    private static func terminal() -> HostLayoutSnapshot.Pane {
        let tabID = UUID()
        return HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: tabID, tabs: [HostLayoutSnapshot.Tab(id: tabID)])
    }

    private static func split(_ a: HostLayoutSnapshot.Pane, _ b: HostLayoutSnapshot.Pane) -> HostLayoutSnapshot.Node {
        .split(id: UUID(), direction: .horizontal, ratio: 0.5, first: .pane(a), second: .pane(b))
    }

    /// A selected Session with System Metrics beside a terminal, and a
    /// background Session with Git Status beside a terminal.
    private struct Fixture {
        let metrics = view("system-metrics")
        let git: HostLayoutSnapshot.Pane = {
            var pane = view("git-status")
            pane.gitStatusPath = "~/src/app"
            return pane
        }()
        let selectedID = UUID()

        var snapshot: HostLayoutSnapshot {
            HostLayoutSnapshot(windows: [], windowsWithRemote: [HostLayoutSnapshot.Window(
                id: UUID(),
                sessions: [session(split(terminal(), metrics), id: selectedID), session(split(terminal(), git))],
                selectedSessionID: selectedID
            )])
        }
    }

    private func pane(_ id: UUID, in store: AppStateStore) throws -> PaneRuntime {
        try #require(store.windows.flatMap(\.sessions).flatMap(\.tree.allPanes).first { $0.id == id })
    }

    private func tearDown(_ store: AppStateStore) {
        for pane in store.windows.flatMap(\.sessions).flatMap(\.tree.allPanes) where pane.kind != .terminal {
            pane.content?.tearDown()
        }
    }

    @Test func restoredRemoteViewsTouchNothingUntilTheServersLoad() throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let fakes = Fakes()
        let (store, _) = makeStore(fixture.snapshot, fakes: fakes)
        defer { tearDown(store) }
        for id in [fixture.metrics.id, fixture.git.id] {
            let restored = try pane(id, in: store)
            let content = try #require(restored.content as? RemoteViewRestoringPaneContent)
            #expect(content.state == .waiting)
            #expect(restored.source.server?.pin == Self.pin)
        }
        #expect(fakes.data.subscribes.isEmpty)
        #expect(store.followsRemoteServerNames)
    }

    @Test func restoredRemoteViewsReadTheirServerOnceItIsListed() throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let fakes = Fakes()
        let (store, directory) = makeStore(fixture.snapshot, fakes: fakes)
        defer { tearDown(store) }
        directory.replace(with: [Self.paired()])
        let metrics = try pane(fixture.metrics.id, in: store)
        let git = try pane(fixture.git.id, in: store)
        let metricsContent = try #require(metrics.content as? SystemMetricsPaneContent)
        let gitContent = try #require(git.content as? GitStatusPaneContent)
        #expect(metricsContent.server?.pin == Self.pin)
        #expect(gitContent.server?.pin == Self.pin)
        #expect(gitContent.directoryPath == "~/src/app")
        #expect(metrics.source == .server(RemoteServerRef(pin: Self.pin, name: "cameron")))
        #expect(git.source.server?.name == "cameron")
        // The selected Session's view reads now; the background one waits paused.
        let metricsSubscribes = fakes.data.subscribes(service: "host")
        #expect(!metricsSubscribes.isEmpty)
        #expect(metricsSubscribes.allSatisfy { !$0.paused && $0.server.pin == Self.pin })
        #expect(fakes.data.subscribes(service: "git").allSatisfy { $0.paused })
    }

    @Test func unpairedServerShowsNotPairedAndNeverSubscribes() throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let fakes = Fakes()
        let (store, directory) = makeStore(fixture.snapshot, fakes: fakes)
        defer { tearDown(store) }
        directory.replace(with: [Self.paired("ffeeddccbbaa9988", shortName: "gordon")])
        directory.replace(with: [Self.paired("ffeeddccbbaa9988", shortName: "gordon")])
        for id in [fixture.metrics.id, fixture.git.id] {
            let content = try #require(try pane(id, in: store).content as? RemoteViewRestoringPaneContent)
            #expect(content.state == .notPaired)
        }
        #expect(fakes.data.subscribes.isEmpty)
    }

    @Test func anUnloadedDirectoryIsNotTakenForUnpaired() throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let fakes = Fakes()
        let (store, directory) = makeStore(fixture.snapshot, fakes: fakes)
        defer { tearDown(store) }
        #expect(!directory.hasLoaded)
        // Installing the hook again runs its immediate refresh.
        store.followRemoteServerNames()
        let content = try #require(try pane(fixture.metrics.id, in: store).content as? RemoteViewRestoringPaneContent)
        #expect(content.state == .waiting)
        #expect(fakes.data.subscribes.isEmpty)
    }

    @Test func aMissingHelperIsNamedAndTheViewComesBack() async throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let fakes = Fakes()
        let (store, directory) = makeStore(fixture.snapshot, fakes: fakes)
        defer { tearDown(store) }
        for _ in 1...2 {
            await directory.reload()
            #expect((try pane(fixture.metrics.id, in: store).content as? RemoteViewRestoringPaneContent)?.state == .waiting)
        }
        await directory.reload()
        for id in [fixture.metrics.id, fixture.git.id] {
            let content = try #require(try pane(id, in: store).content as? RemoteViewRestoringPaneContent)
            #expect(content.state == .cantLoad("Batty's background helper isn't running, so this view's server can't be reached. Batty keeps trying."))
        }
        #expect(fakes.data.subscribes.isEmpty)
        directory.replace(with: [Self.paired()])
        #expect(try pane(fixture.metrics.id, in: store).content is SystemMetricsPaneContent)
        #expect(!fakes.data.subscribes(service: "host").isEmpty)
    }

    @Test(arguments: [
        (RemoteServersLoadProblem.helper(.versionMismatch(gateway: 9, app: 1)), "Batty's background helper is from another version. Quit and reopen Batty to reach this view's server."),
        (.helper(.connected(RemoteCLIAppTests.failedKey)), "This Mac's key couldn't be read: The Keychain is locked."),
        (.call(.storeUnreadable(reason: "bad JSON")), "Batty couldn't read its list of paired servers: bad JSON."),
        (.call(.gatewayUnavailable(reason: "closed")), "Batty's background helper isn't running, so this view's server can't be reached. Batty keeps trying."),
    ])
    func aViewSaysWhyTheListIsMissing(_ problem: RemoteServersLoadProblem, _ text: String) {
        #expect(problem.viewMessage == text)
    }

    @Test func serverPairedLaterResolvesTheView() throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let fakes = Fakes()
        let (store, directory) = makeStore(fixture.snapshot, fakes: fakes)
        defer { tearDown(store) }
        directory.replace(with: [])
        let restoring = try #require(try pane(fixture.metrics.id, in: store).content as? RemoteViewRestoringPaneContent)
        #expect(restoring.state == .notPaired)
        directory.replace(with: [Self.paired()])
        let resolved = try pane(fixture.metrics.id, in: store)
        #expect(resolved.content is SystemMetricsPaneContent)
        #expect(restoring.lifecyclePhase == .tornDown)
        #expect(!fakes.data.subscribes(service: "host").isEmpty)
    }

    @Test func unreachableServerShowsTheOfflineState() throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let fakes = Fakes()
        let (store, directory) = makeStore(fixture.snapshot, fakes: fakes)
        defer { tearDown(store) }
        directory.replace(with: [Self.paired()])
        let content = try #require(try pane(fixture.metrics.id, in: store).content as? SystemMetricsPaneContent)
        let error = RemoteDataFixtures.error(.unreachable)
        try #require(fakes.data.subscription(service: "host")).send(.interrupted(error, attempt: 1, retrying: true))
        #expect(content.remoteStatus == .interrupted(error, lastUpdated: nil))
    }

    @Test func restoredProcessStatusFollowsARestoredRemoteTabByID() throws {
        defer { testDefaults.tearDown() }
        let tabID = UUID()
        // The remote Tab sits behind a local Tab, so it is never shown.
        let localTabID = UUID()
        let terminal = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: localTabID, tabs: [
            HostLayoutSnapshot.Tab(id: localTabID),
            HostLayoutSnapshot.Tab(id: tabID, remote: HostLayoutSnapshot.RemoteTab(serverPin: Self.pin, terminalID: "t9", role: "controller")),
        ])
        var process = Self.view("process-status")
        process.processTarget = HostLayoutSnapshot.ProcessTarget(tabID: tabID)
        let snapshot = HostLayoutSnapshot(windows: [], windowsWithRemote: [HostLayoutSnapshot.Window(id: UUID(), sessions: [Self.session(Self.split(terminal, process))])])
        let fakes = Fakes()
        let (store, directory) = makeStore(snapshot, fakes: fakes)
        defer { tearDown(store) }
        directory.replace(with: [Self.paired()])
        let content = try #require(try pane(process.id, in: store).content as? ProcessStatusPaneContent)
        #expect(content.target == .followingTab(tabID))
        let open = try #require(fakes.data.subscribes.last { $0.open.topic == ProcessesService.processTopic })
        let params = try open.open.params?.decode(ProcessParams.self)
        #expect(params == ProcessParams(target: .terminal(id: "t9"), interval: 1))
        // Nothing connected the Tab.
        #expect(fakes.channel.calls.buffered.isEmpty)
    }

    @Test(arguments: [(false, true), (true, false)])
    func launchWithTheViewsGateClosedTouchesNothingRemote(flag: Bool, optIn: Bool) throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let fakes = Fakes()
        let (store, directory) = makeStore(fixture.snapshot, flag: flag, optIn: optIn, fakes: fakes)
        defer { tearDown(store) }
        directory.replace(with: [Self.paired()])
        let panes = store.windows.flatMap(\.sessions).flatMap(\.tree.allPanes)
        #expect(panes.allSatisfy { $0.kind == .terminal })
        #expect(panes.allSatisfy { $0.source == .thisMac })
        #expect(fakes.data.subscribes.isEmpty)
        #expect(!store.followsRemoteServerNames)
    }
}
