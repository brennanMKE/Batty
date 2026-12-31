// RemoteProjectViewsTests.swift

@testable import BattyHostTestSupport
import BattyXPCCore
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
struct RemoteProjectViewsTests {
    static let gordonRef = RemoteServerRef(pin: "aa11", name: "gordon")
    static let other = GatewayPairedServer(pin: "bb22", name: "Other Mac", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "other")
    static let viewFlags = FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: true)

    static let everyView: [ProjectPane] = [
        .terminal(tabs: [ProjectTab(title: "build", workingDirectory: "."), ProjectTab(workingDirectory: "src")]),
        ProjectPane(kind: .gitStatus, repositoryPath: "repo"),
        ProjectPane(kind: .processStatus),
        ProjectPane(kind: .systemMetrics),
        ProjectPane(kind: .logs, logPredicate: "subsystem == \"x\"", logLevel: "debug"),
        ProjectPane(kind: .lmStudioDashboard),
    ]

    /// No LM Studio: opening in a visible window would start polling it.
    static var storeViews: [ProjectPane] { everyView.filter { $0.kind != .lmStudioDashboard } }

    static let serverKinds: Set<PaneContentKind> = [.gitStatus, .processStatus, .systemMetrics, .logs]

    private func build(
        _ f: RemoteProjectFixture,
        target: ProjectOpenTarget? = nil,
        views: ProjectTreeBuilder.RemoteViews?,
        flags: FeatureFlags = viewFlags
    ) throws -> SplitTree {
        try ProjectTreeBuilder.build(
            project: f.project.opening(on: f.remote),
            isSessionSelected: false,
            flags: flags,
            target: target ?? .remote(server: Self.gordonRef, root: RemoteProjectFixture.remoteRoot, localRoot: nil),
            remoteTab: { RemoteTabSpec(server: $0, request: $1, channel: FakeRemoteChannel(), clock: TestClock()) },
            remoteViews: views)
    }

    private func views(_ data: FakeRemoteData) -> ProjectTreeBuilder.RemoteViews {
        ProjectTreeBuilder.RemoteViews(server: Self.gordonRef, data: data, capabilities: { _ in nil })
    }

    private func viewPane(_ kind: PaneContentKind, in tree: SplitTree) throws -> PaneRuntime {
        try #require(tree.allPanes.first { $0.kind == kind })
    }

    private func tearDownViews(_ tree: SplitTree) {
        for pane in tree.allPanes where pane.kind != .terminal { pane.content?.tearDown() }
    }

    @Test func theViewsGateMatchesWhatOpeningBuilds() throws {
        let cases: [(name: String, flag: Bool, optIn: Bool, servers: [GatewayPairedServer]?, gate: ProjectViewsGate)] = [
            ("flag off", false, true, [RemoteProjectFixture.gordon], .closed),
            ("opt-in off", true, false, [RemoteProjectFixture.gordon], .closed),
            ("opt-in off, not loaded", true, false, nil, .closed),
            ("not loaded", true, true, nil, .waiting),
            ("none paired", true, true, [], .closed),
            ("paired", true, true, [RemoteProjectFixture.gordon], .open),
        ]
        for c in cases {
            let f = try RemoteProjectFixture(optIn: c.optIn, remoteViews: c.flag, servers: c.servers)
            defer { f.tearDown() }
            let views = f.store.projectRemoteViews(for: .remote(server: Self.gordonRef, root: "/srv", localRoot: nil))
            #expect(f.store.projectViewsGate == c.gate, "\(c.name)")
            #expect(f.store.projectViewsReadServers == (views != nil), "\(c.name)")
            #expect(views?.waitsForServers == (c.gate == .closed ? nil : c.gate == .waiting), "\(c.name)")
            #expect(f.store.projectRemoteViews(for: .thisMac(root: "/srv")) == nil, "\(c.name)")
        }
    }

    // MARK: - Builder

    @Test func gitStatusReadsTheProjectFolderOnTheServer() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "repo")])
        defer { f.tearDown() }
        let tree = try build(f, views: views(f.data))
        let git = try viewPane(.gitStatus, in: tree)
        let content = try #require(git.content as? GitStatusPaneContent)
        #expect(git.source == .server(Self.gordonRef))
        #expect(content.server?.pin == "aa11")
        #expect(content.directoryPath == "~/Developer/Batty/repo")
    }

    @Test func gitStatusWithoutARepositoryPathReadsTheProjectFolder() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [.terminal(), ProjectPane(kind: .gitStatus)])
        defer { f.tearDown() }
        let tree = try build(f, views: views(f.data))
        let content = try #require(try viewPane(.gitStatus, in: tree).content as? GitStatusPaneContent)
        #expect(content.directoryPath == "~/Developer/Batty")
    }

    /// `ProjectRemote.directory` drops a `..` that would climb above the
    /// remote folder, as it does for the Tabs.
    @Test func gitStatusRepositoryPathCannotEscapeTheRemoteFolder() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "../../etc")])
        defer { f.tearDown() }
        let tree = try build(f, views: views(f.data))
        let content = try #require(try viewPane(.gitStatus, in: tree).content as? GitStatusPaneContent)
        #expect(content.directoryPath == "~/Developer/Batty/etc")
    }

    @Test func processStatusFollowsTheFirstRemoteTabBuiltBeforeIt() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [
            .terminal(tabs: [ProjectTab(workingDirectory: "."), ProjectTab(workingDirectory: "src")]),
            ProjectPane(kind: .processStatus),
        ])
        defer { f.tearDown() }
        let tree = try build(f, views: views(f.data))
        let terminal = try viewPane(.terminal, in: tree)
        let process = try viewPane(.processStatus, in: tree)
        let content = try #require(process.content as? ProcessStatusPaneContent)
        #expect(process.source == .server(Self.gordonRef))
        #expect(content.server?.pin == "aa11")
        #expect(content.target == .followingTab(terminal.tabs[0].id))
    }

    @Test func processStatusInTheFirstSlotStartsWithNoProcessSelected() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [ProjectPane(kind: .processStatus), .terminal()])
        defer { f.tearDown() }
        let tree = try build(f, views: views(f.data))
        let process = try viewPane(.processStatus, in: tree)
        let content = try #require(process.content as? ProcessStatusPaneContent)
        #expect(process.source == .server(Self.gordonRef))
        #expect(content.target == nil)
    }

    @Test func systemMetricsReadsTheServer() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [.terminal(), ProjectPane(kind: .systemMetrics)])
        defer { f.tearDown() }
        let tree = try build(f, views: views(f.data))
        let metrics = try viewPane(.systemMetrics, in: tree)
        #expect(metrics.source == .server(Self.gordonRef))
        #expect((metrics.content as? SystemMetricsPaneContent)?.server?.pin == "aa11")
    }

    @Test func logsReadsTheServerWithItsPredicateAndLevel() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [.terminal(), ProjectPane(kind: .logs, logPredicate: "process == \"x\"", logLevel: "debug")])
        defer { f.tearDown() }
        let tree = try build(f, views: views(f.data))
        let logs = try viewPane(.logs, in: tree)
        let content = try #require(logs.content as? LogsPaneContent)
        #expect(logs.source == .server(Self.gordonRef))
        #expect(content.server?.pin == "aa11")
        #expect(content.settings == LogsStreamSettings(predicate: "process == \"x\"", level: .debug))
    }

    @Test func logsSlotWithTheRemoteViewsFlagOffStaysUnavailable() throws {
        let f = try RemoteProjectFixture(panes: [.terminal(), ProjectPane(kind: .logs, logPredicate: "x")])
        defer { f.tearDown() }
        let tree = try build(f, views: views(f.data), flags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true))
        let slot = try viewPane(.unavailable, in: tree)
        #expect(slot.content is UnavailableViewPaneContent)
        #expect(slot.source == .thisMac)
    }

    @Test func lmStudioStaysOnThisMac() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [.terminal(), ProjectPane(kind: .lmStudioDashboard)])
        defer { f.tearDown() }
        let tree = try build(f, views: views(f.data))
        let lmStudio = try viewPane(.lmStudioDashboard, in: tree)
        #expect(lmStudio.source == .thisMac)
        tearDownViews(tree)
    }

    @Test func withoutAViewServerARemoteProjectBuildsTodaysViews() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "repo"), ProjectPane(kind: .systemMetrics)])
        defer { f.tearDown() }
        let tree = try build(f, views: nil)
        defer { tearDownViews(tree) }
        let git = try #require(try viewPane(.gitStatus, in: tree).content as? GitStatusPaneContent)
        #expect(git.source is MissingFolderGitStatusSource)
        #expect(git.server == nil)
        #expect((try viewPane(.systemMetrics, in: tree).content as? SystemMetricsPaneContent)?.server == nil)
        #expect(tree.allPanes.filter { $0.kind != .terminal }.allSatisfy { $0.source == .thisMac })
    }

    @Test func aThisMacTargetIgnoresTheViewServer() throws {
        let f = try RemoteProjectFixture(localRootExists: true, remoteViews: true, panes: [.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "repo"), ProjectPane(kind: .systemMetrics)])
        defer { f.tearDown() }
        let tree = try build(f, target: .thisMac(root: f.localRoot.path), views: views(f.data))
        defer { tearDownViews(tree) }
        #expect(tree.allPanes.allSatisfy { $0.source == .thisMac })
        let git = try #require(try viewPane(.gitStatus, in: tree).content as? GitStatusPaneContent)
        #expect(git.server == nil)
        #expect(git.directoryPath == f.localRoot.appendingPathComponent("repo").path)
    }

    /// A Session that isn't selected sets its views up hidden, so any
    /// subscription they open starts paused.
    @Test func serverViewsOfAHiddenSessionSubscribeOnlyPaused() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: Self.everyView)
        defer { f.tearDown() }
        let tree = try build(f, views: views(f.data))
        defer { tearDownViews(tree) }
        #expect(tree.allPanes.filter { Self.serverKinds.contains($0.kind) }.count == 4)
        #expect(f.data.subscribes.allSatisfy { $0.paused && $0.server.pin == "aa11" })
    }

    @Test func waitingViewsAreBuiltAsPlaceholdersThatSubscribeNothing() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: Self.everyView)
        defer { f.tearDown() }
        var waiting = views(f.data)
        waiting.waitsForServers = true
        let tree = try build(f, views: waiting)
        defer { tearDownViews(tree) }
        let serverPanes = tree.allPanes.filter { Self.serverKinds.contains($0.kind) }
        #expect(serverPanes.count == 4)
        for pane in serverPanes {
            let restoring = try #require(pane.content as? RemoteViewRestoringPaneContent)
            #expect(restoring.pin == "aa11")
            #expect(restoring.kind == pane.kind)
            #expect(pane.source.server?.pin == "aa11")
        }
        let git = try #require(try viewPane(.gitStatus, in: tree).content as? RemoteViewRestoringPaneContent)
        #expect(git.restored.spec == .gitStatus(path: "~/Developer/Batty/repo"))
        #expect(f.data.subscribes.isEmpty)
    }

    // MARK: - Opening

    @Test func openingWithTheGateOpenGivesEveryViewTheProjectServer() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: Self.storeViews)
        defer { f.tearDown() }
        let session = try f.open()
        defer { tearDownViews(session.tree) }
        #expect(session.tree.allPanes.filter { Self.serverKinds.contains($0.kind) }.count == 4)
        for pane in session.tree.allPanes where Self.serverKinds.contains(pane.kind) {
            #expect(pane.source.server?.pin == "aa11", "\(pane.kind)")
            #expect(pane.source.server?.name == "gordon", "\(pane.kind)")
        }
        #expect(Set(f.data.subscribes.map(\.server.pin)) == ["aa11"])
    }

    @Test func openingWithTheRemoteViewsFlagOffKeepsTodaysViews() throws {
        let f = try RemoteProjectFixture(remoteViews: false, panes: [.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "repo"), ProjectPane(kind: .systemMetrics)])
        defer { f.tearDown() }
        let session = try f.open()
        defer { tearDownViews(session.tree) }
        #expect(try viewPane(.terminal, in: session.tree).tabs.allSatisfy(\.isRemote))
        let git = try #require(try viewPane(.gitStatus, in: session.tree).content as? GitStatusPaneContent)
        #expect(git.source is MissingFolderGitStatusSource)
        #expect(session.tree.allPanes.filter { $0.kind != .terminal }.allSatisfy { $0.source == .thisMac })
        #expect(f.data.subscribes.isEmpty)
    }

    @Test func openingWithNoPairedServerKeepsViewsLocal() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "repo"), ProjectPane(kind: .systemMetrics)], servers: [])
        defer { f.tearDown() }
        let session = try f.open()
        defer { tearDownViews(session.tree) }
        let tabs = try viewPane(.terminal, in: session.tree).tabs
        #expect(tabs.allSatisfy { $0.remote?.server == RemoteServerRef(pin: "aa11", name: "gordon.local") })
        #expect(session.tree.allPanes.filter { $0.kind != .terminal }.allSatisfy { $0.source == .thisMac })
        #expect(try viewPane(.gitStatus, in: session.tree).content is GitStatusPaneContent)
        #expect(f.data.subscribes.isEmpty)
    }

    /// Right after launch the paired list is empty only because it hasn't
    /// loaded: the views wait for it instead of reading this Mac, then read
    /// the server once it is listed.
    @Test func openingBeforeTheServersLoadWaitsForThemInsteadOfReadingThisMac() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: Self.storeViews, servers: nil)
        defer { f.tearDown() }
        let session = try f.open()
        defer { tearDownViews(session.tree) }
        let serverPanes = session.tree.allPanes.filter { Self.serverKinds.contains($0.kind) }
        #expect(serverPanes.count == 4)
        #expect(serverPanes.allSatisfy { $0.content is RemoteViewRestoringPaneContent && $0.source.server?.pin == "aa11" })
        #expect(f.data.subscribes.isEmpty)

        f.directory.replace(with: [RemoteProjectFixture.gordon])

        for pane in serverPanes {
            #expect(!(pane.content is RemoteViewRestoringPaneContent), "\(pane.kind)")
            #expect(pane.source == .server(Self.gordonRef), "\(pane.kind)")
        }
        let git = try #require(try viewPane(.gitStatus, in: session.tree).content as? GitStatusPaneContent)
        #expect(git.server?.pin == "aa11")
        #expect(git.directoryPath == "~/Developer/Batty/repo")
        #expect(!f.data.subscribes.isEmpty)
        #expect(f.data.subscribes.allSatisfy { $0.server.pin == "aa11" })
    }

    @Test func openingBeforeTheServersLoadWithTheFlagOffKeepsTodaysViews() throws {
        let f = try RemoteProjectFixture(remoteViews: false, panes: [.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "repo")], servers: nil)
        defer { f.tearDown() }
        let session = try f.open()
        defer { tearDownViews(session.tree) }
        let git = try viewPane(.gitStatus, in: session.tree)
        #expect(git.source == .thisMac)
        #expect((git.content as? GitStatusPaneContent)?.source is MissingFolderGitStatusSource)
    }

    @Test func theServerMacOpensLocallyWithLocalViews() throws {
        let f = try RemoteProjectFixture(
            localRootExists: true, remoteRootIsTheLocalRoot: true, remoteViews: true,
            panes: [.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "repo"), ProjectPane(kind: .systemMetrics)],
            servers: [Self.other])
        defer { f.tearDown() }
        let session = try f.open()
        defer { tearDownViews(session.tree) }
        #expect(session.remoteHome == nil)
        #expect(session.tree.allPanes.allSatisfy { $0.source == .thisMac })
        let git = try #require(try viewPane(.gitStatus, in: session.tree).content as? GitStatusPaneContent)
        #expect(git.server == nil)
        #expect(git.directoryPath == f.localRoot.appendingPathComponent("repo").path)
    }

    @Test func anUnpairedProjectServerIsStillReadNotThisMac() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "repo"), ProjectPane(kind: .systemMetrics)], servers: [Self.other])
        defer { f.tearDown() }
        let session = try f.open()
        defer { tearDownViews(session.tree) }
        let unpaired = RemoteServerRef(pin: "aa11", name: "gordon.local")
        for pane in session.tree.allPanes where pane.kind != .terminal {
            #expect(pane.source == .server(unpaired), "\(pane.kind)")
        }
        #expect((try viewPane(.gitStatus, in: session.tree).content as? GitStatusPaneContent)?.server == unpaired)
    }

    @Test func aRemoteHomeChangeLeavesViewSourcesAlone() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "repo"), ProjectPane(kind: .systemMetrics)])
        defer { f.tearDown() }
        let session = try f.open()
        defer { tearDownViews(session.tree) }
        let views = session.tree.allPanes.filter { $0.kind != .terminal }
        let before = views.map { ($0.source, $0.content.map(ObjectIdentifier.init)) }

        f.directory.replace(with: [])

        #expect(session.remoteHome?.server == RemoteServerRef(pin: "aa11", name: "gordon.local"), "unpaired: the stored server")
        for (pane, (source, content)) in zip(views, before) {
            #expect(pane.source == source)
            #expect(pane.content.map(ObjectIdentifier.init) == content)
        }
    }

    @Test func readFromSwitchesAProjectViewToThisMacAndBack() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [
            .terminal(tabs: [ProjectTab(workingDirectory: ".")]),
            ProjectPane(kind: .processStatus),
            ProjectPane(kind: .systemMetrics),
        ])
        defer { f.tearDown() }
        let session = try f.open()
        defer { tearDownViews(session.tree) }
        let stub: @MainActor (PaneContentKind, PaneSource) -> (any PaneContentLifecycle)? = { kind, _ in
            switch kind {
            case .processStatus: ProcessStatusPaneContent(server: Self.gordonRef, target: nil, tabLookup: { _ in nil }, data: f.data)
            default: SystemMetricsPaneContent(server: Self.gordonRef, data: f.data)
            }
        }
        for kind in [PaneContentKind.systemMetrics, .processStatus] {
            let view = try viewPane(kind, in: session.tree)
            #expect(f.store.readFrom(paneID: view.id, source: .thisMac, contentFactory: stub), "\(kind)")
            #expect(view.source == .thisMac)
            #expect(f.store.readFrom(paneID: view.id, source: .server(Self.gordonRef), contentFactory: stub), "\(kind)")
            #expect(view.source == .server(Self.gordonRef))
        }
    }

    // MARK: - Update Project

    private func serverPane(_ kind: PaneContentKind, pin: String = "aa11", content: @escaping @MainActor (RemoteServerRef) -> any PaneContentLifecycle) -> PaneRuntime {
        let server = RemoteServerRef(pin: pin, name: "gordon")
        return PaneRuntime(kind: kind, source: .server(server), isSessionSelected: false, contentFactory: { _ in content(server) })
    }

    private func capture(_ panes: [PaneRuntime], remote: ProjectRemote?, git: @escaping @MainActor (PaneRuntime) -> String?) -> SessionProjectCapture {
        let terminal = PaneRuntime(tabs: [TabRuntime(workingDirectory: "/Users/test/proj")])
        let node = panes.reduce(SplitTreeNode.leaf(terminal)) { left, pane in
            .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: left, right: .leaf(pane))
        }
        return SessionProjectCapture.capture(session: SessionRuntime(title: "S", tree: SplitTree(root: node), colorIndex: 0), root: "/Users/test/proj", homeDirectory: "/Users/test", sessionRemote: remote, gitDirectory: git)
    }

    private static let projectRemote = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon.local", rootPath: "~/Developer/Batty")

    @Test func updateOfARemoteProjectKeepsViewsReadingItsServer() {
        let data = FakeRemoteData()
        let git = serverPane(.gitStatus) { GitStatusPaneContent(directoryPath: "~/Developer/Batty/repo", server: $0, data: data) }
        let process = serverPane(.processStatus) { ProcessStatusPaneContent(server: $0, target: nil, tabLookup: { _ in nil }, data: data) }
        let metrics = serverPane(.systemMetrics) { SystemMetricsPaneContent(server: $0, data: data) }
        let logs = serverPane(.logs) { LogsPaneContent(settings: LogsStreamSettings(predicate: "x", level: .info), server: $0, data: data, capabilities: { _ in nil }) }
        let captured = capture([git, process, metrics, logs], remote: Self.projectRemote, git: { ($0.content as? GitStatusPaneContent)?.directoryPath })
        let panes = captured.layout.root.panes
        #expect(panes.map(\.kind) == [.terminal, .gitStatus, .processStatus, .systemMetrics, .logs])
        #expect(panes[1] == ProjectPane(kind: .gitStatus, repositoryPath: "repo"))
        #expect(panes[4] == ProjectPane(kind: .logs, logPredicate: "x", logLevel: "info"))
        #expect(captured.notes.isEmpty)
    }

    @Test func updateOfARemoteProjectAcceptsTheServersAbsoluteHome() {
        let data = FakeRemoteData()
        let git = serverPane(.gitStatus) { GitStatusPaneContent(directoryPath: "/Users/brennan/Developer/Batty/repo", server: $0, data: data) }
        let captured = capture([git], remote: Self.projectRemote, git: { ($0.content as? GitStatusPaneContent)?.directoryPath })
        #expect(captured.layout.root.panes.last == ProjectPane(kind: .gitStatus, repositoryPath: "repo"))
    }

    @Test func updateOfARemoteProjectStillDropsViewsReadingAnotherServer() {
        let data = FakeRemoteData()
        let mine = serverPane(.systemMetrics) { SystemMetricsPaneContent(server: $0, data: data) }
        let theirs = serverPane(.systemMetrics, pin: "bb22") { SystemMetricsPaneContent(server: $0, data: data) }
        let captured = capture([mine, theirs], remote: Self.projectRemote, git: { _ in nil })
        #expect(captured.layout.root.panes.map(\.kind) == [.terminal, .systemMetrics])
        #expect(!captured.paneIDs.values.contains(theirs.id))
        #expect(captured.paneIDs.values.contains(mine.id))
    }

    @Test func saveAsANewProjectStillDropsEveryServerView() {
        let data = FakeRemoteData()
        let mine = serverPane(.systemMetrics) { SystemMetricsPaneContent(server: $0, data: data) }
        let captured = capture([mine], remote: nil, git: { _ in nil })
        #expect(captured.layout.root.panes.map(\.kind) == [.terminal])
    }

    @Test func aServerGitStatusOutsideTheRemoteFolderIsStoredAsTheRootWithANote() {
        let data = FakeRemoteData()
        let git = serverPane(.gitStatus) { GitStatusPaneContent(directoryPath: "~/Elsewhere", server: $0, data: data) }
        let captured = capture([git], remote: Self.projectRemote, git: { ($0.content as? GitStatusPaneContent)?.directoryPath })
        #expect(captured.layout.root.panes.last == ProjectPane(kind: .gitStatus))
        #expect(captured.notes[.repository(slot: 1)] != nil)
    }

    @Test func aWaitingServerGitStatusKeepsItsFolder() throws {
        let f = try RemoteProjectFixture(remoteViews: true, panes: [.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "repo"), ProjectPane(kind: .logs, logPredicate: "x")], servers: nil)
        defer { f.tearDown() }
        let session = try f.open()
        defer { tearDownViews(session.tree) }
        let captured = SessionProjectCapture.capture(session: session, root: f.project.rootPath, sessionRemote: f.remote)
        #expect(captured.layout.root.panes.dropFirst().map { $0 } == [ProjectPane(kind: .gitStatus, repositoryPath: "repo"), ProjectPane(kind: .logs, logPredicate: "x")])
    }
}
