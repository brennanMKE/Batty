// SplitTreeRemoteSourceTests.swift

@testable import BattyHostTestSupport
import BelfryProtocol
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
struct SplitTreeRemoteSourceTests {
    static let server = RemoteServerRef(pin: "aa11bb22", name: "gordon")
    static let localFolder = "/Users/test/Developer/LocalRepo"
    static let remoteFolder = "/home/me/remote-repo"

    static let other = RemoteServerRef(pin: "cc33dd44", name: "cameron")

    private func remoteSpec(_ request: RemoteTerminalRequest = .attach(terminalID: "t1", role: .controller)) -> RemoteTabSpec {
        RemoteTabSpec(server: Self.server, request: request, channel: FakeRemoteChannel(), clock: TestClock())
    }

    /// The server reports `folder` as the terminal's working directory.
    private func report(_ folder: String?, on tab: TabRuntime, connection: RemoteConnectionState = .live(.controller)) {
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: connection, metadata: TerminalMetadata(workingDirectory: folder)))
    }

    private func localTab(folder: String? = Self.localFolder) -> TabRuntime {
        TabRuntime(workingDirectory: folder, hostBridgeFactory: .disabled)
    }

    /// A tree whose only Pane holds a local Tab and, active, a remote Tab
    /// the server reports at `remoteFolder`. With `keepLocal: false` the
    /// local Tab is removed. The folder is also the Tab's configured one, the
    /// folder a terminal split inherits.
    private func remoteTree(
        keepLocal: Bool = false,
        remoteFolder: String? = Self.remoteFolder,
        request: RemoteTerminalRequest = .attach(terminalID: "t1", role: .controller)
    ) throws -> (SplitTree, PaneRuntime, TabRuntime) {
        let local = localTab()
        let pane = PaneRuntime(tabs: [local])
        let remote = try #require(pane.addRemoteTab(remoteSpec(request)))
        remote.terminal.configuration.workingDirectory = remoteFolder
        if let remoteFolder { report(remoteFolder, on: remote) }
        if !keepLocal { pane.removeTab(id: local.id) }
        return (SplitTree(root: .leaf(pane)), pane, remote)
    }

    private func localTree() -> (SplitTree, PaneRuntime, TabRuntime) {
        let tab = localTab()
        let pane = PaneRuntime(tabs: [tab])
        return (SplitTree(root: .leaf(pane)), pane, tab)
    }

    private func split(
        _ tree: SplitTree, from pane: PaneRuntime, kind: PaneContentKind, pid: Int32? = nil, path: String? = nil,
        logsSettings: LogsStreamSettings? = nil, source: PaneSource = .thisMac, gate: Bool = false, selected: Bool = false
    ) throws -> PaneRuntime {
        try #require(tree.splitPane(id: pane.id, direction: .horizontal, kind: kind, processStatusPid: pid, path: path,
                                    logsSettings: logsSettings, source: source, remoteViewsGateOpen: gate, isSessionSelected: selected))
    }

    /// The server Git Status a gate-open split built.
    private func serverGit(_ pane: PaneRuntime, on server: RemoteServerRef = Self.server) throws -> GitStatusPaneContent {
        #expect(pane.source == .server(server))
        let content = try #require(pane.content as? GitStatusPaneContent)
        #expect(content.server == server)
        #expect(content.source is RemoteGitStatusSource)
        #expect(content.directoryPath != NSHomeDirectory())
        return content
    }

    private func tearDown(_ tree: SplitTree) {
        tree.allPanes.forEach { $0.content?.tearDown() }
    }

    private func lookup(_ tree: SplitTree) -> (UUID) -> TabRuntime? {
        { [weak tree] id in tree?.allPanes.flatMap(\.tabs).first { $0.id == id } }
    }

    private func processStatusPane(in tree: SplitTree, splitting pane: PaneRuntime, following tabID: UUID) throws -> PaneRuntime {
        let lookup = lookup(tree)
        let process = tree.splitPane(
            id: pane.id,
            direction: .horizontal,
            kind: .processStatus,
            contentFactory: { _ in ProcessStatusPaneContent(target: .followingTab(tabID), tabLookup: lookup) },
            isSessionSelected: false
        )
        return try #require(process)
    }

    private func expectUnavailable(_ pane: PaneRuntime, kind: PaneContentKind) {
        let content = pane.content as? RemoteViewUnavailablePaneContent
        #expect(content != nil)
        #expect(content?.kind == kind)
        #expect(content?.server.name == "gordon")
        #expect(pane.kind == kind)
        #expect(pane.content as? GitStatusPaneContent == nil)
        #expect(pane.content as? ProcessStatusPaneContent == nil)
    }

    @Test func gitStatusFromARemoteTabShowsTheUnavailableState() throws {
        let (tree, pane, _) = try remoteTree()
        expectUnavailable(try split(tree, from: pane, kind: .gitStatus), kind: .gitStatus)
    }

    @Test func processStatusFromARemoteTabShowsTheUnavailableState() throws {
        let (tree, pane, _) = try remoteTree()
        expectUnavailable(try split(tree, from: pane, kind: .processStatus), kind: .processStatus)
    }

    @Test func gitStatusFromALocalTabStillScansItsFolder() throws {
        let (tree, pane, _) = localTree()
        let content = try #require(try split(tree, from: pane, kind: .gitStatus).content as? GitStatusPaneContent)
        #expect(content.directoryPath == Self.localFolder)
    }

    @Test func processStatusFromALocalTabStillFollowsIt() throws {
        let (tree, pane, tab) = localTree()
        let content = try #require(try split(tree, from: pane, kind: .processStatus).content as? ProcessStatusPaneContent)
        #expect(content.target == .followingTab(tab.id))
    }

    @Test func gitStatusFromARemoteActiveTabWithALocalSiblingFolderShowsTheUnavailableState() throws {
        let (tree, pane, remote) = try remoteTree(keepLocal: true, remoteFolder: nil)
        #expect(pane.activeTabID == remote.id)
        expectUnavailable(try split(tree, from: pane, kind: .gitStatus), kind: .gitStatus)
    }

    @Test func gitStatusFromAProcessStatusFollowingARemoteTabShowsTheUnavailableState() throws {
        let (tree, pane, remote) = try remoteTree()
        let process = try processStatusPane(in: tree, splitting: pane, following: remote.id)
        expectUnavailable(try split(tree, from: process, kind: .gitStatus), kind: .gitStatus)
    }

    @Test func processStatusFromAProcessStatusFollowingARemoteTabShowsTheUnavailableState() throws {
        let (tree, pane, remote) = try remoteTree()
        let process = try processStatusPane(in: tree, splitting: pane, following: remote.id)
        expectUnavailable(try split(tree, from: process, kind: .processStatus), kind: .processStatus)
    }

    @Test func gitStatusFromSystemMetricsWhoseFallbackTerminalIsRemoteShowsTheUnavailableState() throws {
        let (tree, pane, _) = try remoteTree()
        let made = tree.splitPane(id: pane.id, direction: .horizontal, kind: .systemMetrics, contentFactory: { _ in nil }, isSessionSelected: false)
        let metrics = try #require(made)
        expectUnavailable(try split(tree, from: metrics, kind: .gitStatus), kind: .gitStatus)
    }

    @Test func gitStatusFromAGitStatusPaneKeepsItsFolderWhenTheFallbackTabIsRemote() throws {
        let (tree, pane, _) = try remoteTree()
        let made = tree.splitPane(
            id: pane.id, direction: .horizontal, kind: .gitStatus,
            contentFactory: { _ in GitStatusPaneContent(directoryPath: Self.localFolder) },
            isSessionSelected: false
        )
        let git = try #require(made)
        let content = try #require(try split(tree, from: git, kind: .gitStatus).content as? GitStatusPaneContent)
        #expect(content.directoryPath == Self.localFolder)
    }

    @Test func explicitPathAndPidStillWinFromARemoteTab() throws {
        let (tree, pane, _) = try remoteTree()
        let git = try #require(try split(tree, from: pane, kind: .gitStatus, path: Self.localFolder).content as? GitStatusPaneContent)
        #expect(git.directoryPath == Self.localFolder)
        let process = try #require(try split(tree, from: pane, kind: .processStatus, pid: 42).content as? ProcessStatusPaneContent)
        #expect(process.target == .pinned(42))
    }

    @Test func processStatusFromARemoteProcessStatusDoesNotCarryItsServerTarget() throws {
        let (tree, pane, _) = localTree()
        let made = tree.splitPane(
            id: pane.id,
            direction: .horizontal,
            kind: .processStatus,
            contentFactory: { _ in ProcessStatusPaneContent(server: Self.server, target: .pinned(42), tabLookup: { _ in nil }, data: FakeRemoteData()) },
            isSessionSelected: false
        )
        let remote = try #require(made)
        defer { remote.content?.tearDown() }
        let inherited = SplitTree.inheritedSource(from: remote, in: tree, tabLookup: lookup(tree))
        #expect(inherited.processTarget == nil)
        #expect(inherited.followedServer == Self.server)
        expectUnavailable(try split(tree, from: remote, kind: .processStatus), kind: .processStatus)
    }

    @Test func terminalSplitFromARemoteTabDoesNotInheritItsFolder() throws {
        let (tree, pane, remote) = try remoteTree()
        let inherited = SplitTree.inheritedSource(from: pane, in: tree, tabLookup: lookup(tree))
        #expect(inherited.step == .terminal)
        #expect(inherited.workingDirectory == nil)
        #expect(inherited.serverFolder == Self.remoteFolder)
        let newPane = tree.splitFocusedPane(direction: .vertical, inheritingFrom: pane)
        #expect(newPane.kind == .terminal)
        #expect(newPane.activeTab?.isRemote == false)
        #expect(newPane.activeTab?.terminal.configuration.workingDirectory == nil)

        // A view that follows the remote Tab.
        let following = PaneRuntime(
            tabs: [TabRuntime(hostBridgeFactory: .disabled)], kind: .processStatus,
            contentFactory: { _ in ProcessStatusPaneContent(target: .followingTab(remote.id), tabLookup: lookup(tree)) })
        let followed = SplitTree.inheritedSource(from: following, in: tree, tabLookup: lookup(tree))
        #expect(followed.step == .followedTab)
        #expect(followed.workingDirectory == nil)
        following.content?.tearDown()

        // A view with no folder of its own falls back to the remote Tab.
        let metrics = try split(tree, from: pane, kind: .systemMetrics)
        defer { tearDown(tree) }
        let fallback = SplitTree.inheritedSource(from: metrics, in: SplitTree(root: .leaf(pane)), tabLookup: lookup(tree))
        #expect(fallback.step == .recentTerminal)
        #expect(fallback.workingDirectory == nil)
    }

    @Test func terminalSplitFromARemoteTabKeepsALocalSiblingsFolder() throws {
        let (tree, pane, _) = try remoteTree(keepLocal: true, remoteFolder: nil)
        #expect(pane.activeTab?.isRemote == true)
        let newPane = tree.splitFocusedPane(direction: .vertical, inheritingFrom: pane)
        #expect(newPane.activeTab?.terminal.configuration.workingDirectory == Self.localFolder)
    }

    @Test func terminalSplitFromAServerGitStatusPaneDoesNotInheritItsFolder() throws {
        let (tree, pane, _) = try remoteTree()
        let git = try split(tree, from: pane, kind: .gitStatus, gate: true)
        defer { tearDown(tree) }
        #expect(try serverGit(git).directoryPath == Self.remoteFolder)
        let inherited = SplitTree.inheritedSource(from: git, in: tree, tabLookup: lookup(tree))
        #expect(inherited.step == .gitStatusDirectory)
        #expect(inherited.workingDirectory == nil)
        #expect(inherited.serverFolder == Self.remoteFolder)
        let newPane = tree.splitFocusedPane(direction: .vertical, inheritingFrom: git)
        #expect(newPane.activeTab?.terminal.configuration.workingDirectory == nil)
    }

    @Test(arguments: [PaneContentKind.gitStatus, .processStatus])
    func splittingFromTheUnavailablePaneCarriesTheServer(kind: PaneContentKind) throws {
        let (tree, pane, _) = try remoteTree()
        let unavailable = try split(tree, from: pane, kind: .gitStatus)
        expectUnavailable(try split(tree, from: unavailable, kind: kind), kind: kind)
    }

    @Test func inheritedSourceReportsTheServerOnlyForRemoteTabs() throws {
        let (remoteTree, remotePane, _) = try remoteTree()
        let remote = SplitTree.inheritedSource(from: remotePane, in: remoteTree, tabLookup: lookup(remoteTree))
        #expect(remote.directoryServer == Self.server)
        #expect(remote.followedServer == Self.server)

        let (localTree, localPane, _) = localTree()
        let local = SplitTree.inheritedSource(from: localPane, in: localTree, tabLookup: lookup(localTree))
        #expect(local.directoryServer == nil)
        #expect(local.followedServer == nil)
        #expect(local.workingDirectory == Self.localFolder)
    }

    // MARK: Gate open (#0878)

    @Test func gitStatusFromARemoteTabReadsItsFolderOnTheServer() throws {
        let (tree, pane, _) = try remoteTree()
        defer { tearDown(tree) }
        let content = try serverGit(try split(tree, from: pane, kind: .gitStatus, gate: true))
        #expect(content.directoryPath == Self.remoteFolder)
        #expect(!(content.source is LocalGitStatusSource))
    }

    @Test func gitStatusFromARemoteTabPrefersTheReportedFolderOverTheCreateFolder() throws {
        let (tree, pane, _) = try remoteTree(remoteFolder: "/srv/now", request: .create(workingDirectory: "/srv/created", command: nil, labels: [:]))
        defer { tearDown(tree) }
        #expect(try serverGit(try split(tree, from: pane, kind: .gitStatus, gate: true)).directoryPath == "/srv/now")
    }

    @Test func gitStatusFromARemoteTabUsesTheCreateFolderBeforeAnyReport() throws {
        let (tree, pane, remote) = try remoteTree(remoteFolder: nil, request: .create(workingDirectory: "/srv/created", command: nil, labels: [:]))
        defer { tearDown(tree) }
        #expect(try serverGit(try split(tree, from: pane, kind: .gitStatus, gate: true)).directoryPath == "/srv/created")
        #expect(remote.remote?.hasWorkingDirectoryWaitersForTesting == false)
    }

    @Test func gitStatusFromARemoteTabWithNoFolderWaitsForTheReport() throws {
        let (tree, pane, remote) = try remoteTree(remoteFolder: nil)
        defer { tearDown(tree) }
        let content = try serverGit(try split(tree, from: pane, kind: .gitStatus, gate: true, selected: true))
        #expect(content.directoryPath == "")
        #expect(content.state == .awaitingFolder)
        #expect(remote.remote?.hasWorkingDirectoryWaitersForTesting == true)
        report("/srv/repo", on: remote)
        #expect(content.directoryPath == "/srv/repo")
        #expect(content.state == .loading)
        #expect(remote.remote?.hasWorkingDirectoryWaitersForTesting == false)
    }

    @Test func gitStatusAdoptsOnlyTheFirstReportedFolder() throws {
        let (tree, pane, remote) = try remoteTree(remoteFolder: nil)
        defer { tearDown(tree) }
        let content = try serverGit(try split(tree, from: pane, kind: .gitStatus, gate: true, selected: true))
        report("/srv/repo", on: remote)
        report("/srv/other", on: remote)
        #expect(content.directoryPath == "/srv/repo")
    }

    @Test func aFolderChosenBeforeTheReportIsKept() throws {
        let (tree, pane, remote) = try remoteTree(remoteFolder: nil)
        defer { tearDown(tree) }
        let content = try serverGit(try split(tree, from: pane, kind: .gitStatus, gate: true, selected: true))
        content.changeDirectory(to: "/srv/chosen")
        #expect(remote.remote?.hasWorkingDirectoryWaitersForTesting == false)
        report("/srv/repo", on: remote)
        #expect(content.directoryPath == "/srv/chosen")
    }

    @Test func closingTheGitStatusPaneCancelsItsFolderWait() throws {
        let (tree, pane, remote) = try remoteTree(remoteFolder: nil)
        defer { tearDown(tree) }
        let content = try serverGit(try split(tree, from: pane, kind: .gitStatus, gate: true, selected: true))
        content.tearDown()
        #expect(remote.remote?.hasWorkingDirectoryWaitersForTesting == false)
        report("/srv/repo", on: remote)
        #expect(content.directoryPath == "")
    }

    @Test func aTabThatEndsBeforeReportingLeavesTheGitStatusAwaiting() throws {
        let (tree, pane, remote) = try remoteTree(remoteFolder: nil)
        defer { tearDown(tree) }
        let content = try serverGit(try split(tree, from: pane, kind: .gitStatus, gate: true, selected: true))
        report(nil, on: remote, connection: .ended(exitCode: 0))
        #expect(content.directoryPath == "")
        #expect(content.state == .awaitingFolder)
        #expect(remote.remote?.hasWorkingDirectoryWaitersForTesting == false)
    }

    @Test func gitStatusFromARemoteTabInAProtectedFolderShowsTheWarning() throws {
        let (tree, pane, _) = try remoteTree(remoteFolder: "/Users/me/Desktop/repo")
        defer { tearDown(tree) }
        let content = try serverGit(try split(tree, from: pane, kind: .gitStatus, gate: true, selected: true))
        #expect(content.state == .protectedFolder(path: "/Users/me/Desktop/repo"))
    }

    @Test func gitStatusFromSystemMetricsWhoseFallbackTerminalIsRemoteReadsTheServer() throws {
        let (tree, pane, _) = try remoteTree()
        defer { tearDown(tree) }
        let made = tree.splitPane(id: pane.id, direction: .horizontal, kind: .systemMetrics, contentFactory: { _ in nil }, isSessionSelected: false)
        let metrics = try #require(made)
        #expect(try serverGit(try split(tree, from: metrics, kind: .gitStatus, gate: true)).directoryPath == Self.remoteFolder)
    }

    @Test func gitStatusFromSystemMetricsWhoseFallbackTerminalIsAFolderlessRemoteTabAwaits() throws {
        let (tree, pane, remote) = try remoteTree(remoteFolder: nil)
        defer { tearDown(tree) }
        let made = tree.splitPane(id: pane.id, direction: .horizontal, kind: .systemMetrics, contentFactory: { _ in nil }, isSessionSelected: false)
        let metrics = try #require(made)
        #expect(try serverGit(try split(tree, from: metrics, kind: .gitStatus, gate: true)).directoryPath == "")
        #expect(remote.remote?.hasWorkingDirectoryWaitersForTesting == true)
        // Gate closed: the placeholder, not a scan of this Mac's home folder.
        expectUnavailable(try split(tree, from: metrics, kind: .gitStatus), kind: .gitStatus)
    }

    @Test func gitStatusFromAProcessStatusFollowingARemoteTabReadsTheServer() throws {
        let (tree, pane, remote) = try remoteTree()
        defer { tearDown(tree) }
        let process = try processStatusPane(in: tree, splitting: pane, following: remote.id)
        #expect(try serverGit(try split(tree, from: process, kind: .gitStatus, gate: true)).directoryPath == Self.remoteFolder)
    }

    @Test func gitStatusFromAServerGitStatusPaneKeepsItsServerAndFolder() throws {
        let (tree, pane, _) = localTree()
        defer { tearDown(tree) }
        let made = tree.splitPane(
            id: pane.id, direction: .horizontal, kind: .gitStatus,
            contentFactory: { _ in GitStatusPaneContent(directoryPath: "/srv/repo", server: Self.server) },
            isSessionSelected: false
        )
        let git = try #require(made)
        #expect(try serverGit(try split(tree, from: git, kind: .gitStatus, gate: true)).directoryPath == "/srv/repo")
        expectUnavailable(try split(tree, from: git, kind: .gitStatus), kind: .gitStatus)
    }

    @Test func gitStatusFromTheUnavailablePlaceholderWithTheGateOpenAwaitsAFolder() throws {
        let (tree, pane, remote) = try remoteTree()
        defer { tearDown(tree) }
        let unavailable = try split(tree, from: pane, kind: .gitStatus)
        let content = try serverGit(try split(tree, from: unavailable, kind: .gitStatus, gate: true))
        #expect(content.directoryPath == "")
        #expect(remote.remote?.hasWorkingDirectoryWaitersForTesting == false)
    }

    @Test func gitStatusFromARemoteTabWithTheGateClosedShowsTheUnavailableState() throws {
        let (tree, pane, _) = try remoteTree()
        let made = try split(tree, from: pane, kind: .gitStatus, gate: false)
        expectUnavailable(made, kind: .gitStatus)
        #expect(made.source == .thisMac)
    }

    @Test func gitStatusFromALocalTabWithTheGateOpenIsUnchanged() throws {
        let (tree, pane, _) = localTree()
        defer { tearDown(tree) }
        let made = try split(tree, from: pane, kind: .gitStatus, gate: true)
        #expect(made.source == .thisMac)
        let content = try #require(made.content as? GitStatusPaneContent)
        #expect(content.directoryPath == Self.localFolder)
        #expect(content.server == nil)
        #expect(content.source is LocalGitStatusSource)
    }

    @Test func explicitServerStillWinsOverTheRemoteTab() throws {
        let (tree, pane, _) = try remoteTree()
        defer { tearDown(tree) }
        let content = try serverGit(try split(tree, from: pane, kind: .gitStatus, path: "/x", source: .server(Self.other), gate: true), on: Self.other)
        #expect(content.directoryPath == "/x")
    }

    @Test func explicitPathAndPidStillWinFromARemoteTabWithTheGateOpen() throws {
        let (tree, pane, _) = try remoteTree()
        defer { tearDown(tree) }
        let made = try split(tree, from: pane, kind: .gitStatus, path: Self.localFolder, gate: true)
        #expect(made.source == .thisMac)
        let git = try #require(made.content as? GitStatusPaneContent)
        #expect(git.directoryPath == Self.localFolder)
        #expect(git.server == nil)
        let process = try #require(try split(tree, from: pane, kind: .processStatus, pid: 42, gate: true).content as? ProcessStatusPaneContent)
        #expect(process.target == .pinned(42))
    }

    @Test func inheritedSourceReportsTheServerFolderAndTabForRemoteTabs() throws {
        let (remoteTree, remotePane, remoteTab) = try remoteTree()
        let remote = SplitTree.inheritedSource(from: remotePane, in: remoteTree, tabLookup: lookup(remoteTree))
        #expect(remote.serverFolder == Self.remoteFolder)
        #expect(remote.directoryRemoteTabID == remoteTab.id)

        let (localTree, localPane, _) = localTree()
        let local = SplitTree.inheritedSource(from: localPane, in: localTree, tabLookup: lookup(localTree))
        #expect(local.serverFolder == nil)
        #expect(local.directoryRemoteTabID == nil)
    }

    @Test func effectiveSplitSourceIsTheInheritedServerForAGateOpenView() throws {
        let (tree, pane, _) = try remoteTree()
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .gitStatus, remoteViewsGateOpen: true) == .server(Self.server))
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .gitStatus, path: "/x", remoteViewsGateOpen: true) == .thisMac)
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .processStatus, remoteViewsGateOpen: true) == .server(Self.server))
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .systemMetrics, remoteViewsGateOpen: true) == .server(Self.server))
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .logs, remoteViewsGateOpen: true) == .server(Self.server))
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .processStatus, processStatusPid: 42, remoteViewsGateOpen: true) == .thisMac)
        for kind in [PaneContentKind.gitStatus, .processStatus, .systemMetrics, .logs] {
            #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: kind, remoteViewsGateOpen: false) == .thisMac)
        }
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .gitStatus, source: .server(Self.other), remoteViewsGateOpen: true) == .server(Self.other))
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .terminal, source: .server(Self.other), remoteViewsGateOpen: true) == .server(Self.other))

        let (localTree, localPane, _) = localTree()
        for kind in [PaneContentKind.gitStatus, .processStatus, .systemMetrics, .logs] {
            #expect(localTree.effectiveSplitSource(forPaneID: localPane.id, kind: kind, remoteViewsGateOpen: true) == .thisMac)
        }
        #expect(localTree.effectiveSplitSource(forPaneID: UUID(), kind: .gitStatus, remoteViewsGateOpen: true) == nil)
    }

    // MARK: - Process Status and System Metrics read the Tab's server (#0875)

    /// A Pane that reads `server`, not the placeholder.
    private func expectServerView(_ pane: PaneRuntime, kind: PaneContentKind, server: RemoteServerRef = Self.server) {
        #expect(pane.kind == kind)
        #expect(pane.source == .server(server))
        #expect(pane.content as? RemoteViewUnavailablePaneContent == nil)
    }

    private func serverProcess(_ pane: PaneRuntime, server: RemoteServerRef = Self.server) throws -> ProcessStatusPaneContent {
        expectServerView(pane, kind: .processStatus, server: server)
        let content = try #require(pane.content as? ProcessStatusPaneContent)
        #expect(content.server == server)
        return content
    }

    private func serverMetrics(_ pane: PaneRuntime, server: RemoteServerRef = Self.server) throws -> SystemMetricsPaneContent {
        expectServerView(pane, kind: .systemMetrics, server: server)
        let content = try #require(pane.content as? SystemMetricsPaneContent)
        #expect(content.server == server)
        return content
    }

    @Test func systemMetricsFromARemoteTabReadsItsServer() throws {
        let (tree, pane, _) = try remoteTree()
        defer { tearDown(tree) }
        _ = try serverMetrics(try split(tree, from: pane, kind: .systemMetrics, gate: true))
    }

    @Test func systemMetricsFromARemoteTabWithTheGateClosedShowsThisMac() throws {
        let (tree, pane, _) = try remoteTree()
        defer { tearDown(tree) }
        let made = try split(tree, from: pane, kind: .systemMetrics, gate: false)
        #expect(made.source == .thisMac)
        #expect(try #require(made.content as? SystemMetricsPaneContent).server == nil)
    }

    @Test func systemMetricsFromALocalTabWithTheGateOpenIsUnchanged() throws {
        let (tree, pane, _) = localTree()
        defer { tearDown(tree) }
        let made = try split(tree, from: pane, kind: .systemMetrics, gate: true)
        #expect(made.source == .thisMac)
        #expect(try #require(made.content as? SystemMetricsPaneContent).server == nil)
    }

    @Test func logsFromARemoteTabReadsTheServer() throws {
        let (tree, pane, _) = try remoteTree()
        defer { tearDown(tree) }
        let made = try split(tree, from: pane, kind: .logs, gate: true)
        expectServerView(made, kind: .logs)
        let content = try #require(made.content as? LogsPaneContent)
        #expect(content.server == Self.server)
        #expect(content.settings.isPredicateBlank)
    }

    static let logsSettings = LogsStreamSettings(predicate: #"subsystem == "co.sstools.Belfry""#, level: .info)

    @Test func explicitServerLogsPaneTakesTheRequestedSettings() throws {
        let (tree, pane, _) = localTree()
        defer { tearDown(tree) }
        let made = try split(tree, from: pane, kind: .logs, logsSettings: Self.logsSettings, source: .server(Self.server))
        #expect(made.source == .server(Self.server))
        let content = try #require(made.content as? LogsPaneContent)
        #expect(content.server == Self.server)
        #expect(content.settings == Self.logsSettings)
    }

    @Test func logsFromARemoteTabTakesTheRequestedSettings() throws {
        let (tree, pane, _) = try remoteTree()
        defer { tearDown(tree) }
        let made = try split(tree, from: pane, kind: .logs, logsSettings: Self.logsSettings, gate: true)
        expectServerView(made, kind: .logs)
        let content = try #require(made.content as? LogsPaneContent)
        #expect(content.server == Self.server)
        #expect(content.settings == Self.logsSettings)
    }

    @Test func localLogsSplitTakesTheRequestedSettings() throws {
        let (tree, pane, _) = localTree()
        defer { tearDown(tree) }
        let made = try split(tree, from: pane, kind: .logs, logsSettings: Self.logsSettings)
        #expect(made.source == .thisMac)
        let content = try #require(made.content as? LogsPaneContent)
        #expect(content.server == nil)
        #expect(content.settings == Self.logsSettings)
        #expect(content.status == .paused)
    }

    @Test func logsFromARemoteTabWithTheGateClosedReadsThisMac() throws {
        let (tree, pane, _) = try remoteTree()
        defer { tearDown(tree) }
        let made = try split(tree, from: pane, kind: .logs, gate: false)
        #expect(made.source == .thisMac)
        #expect(try #require(made.content as? LogsPaneContent).server == nil)
    }

    @Test func processStatusFromARemoteTabFollowsItsTerminalOnTheServer() throws {
        let (tree, pane, remote) = try remoteTree()
        defer { tearDown(tree) }
        #expect(try serverProcess(try split(tree, from: pane, kind: .processStatus, gate: true)).target == .followingTab(remote.id))
    }

    @Test func processStatusFromARemoteTabWaitsForItsTerminalID() throws {
        // A create: the terminal's id isn't known until the server names it.
        let (tree, pane, remote) = try remoteTree(remoteFolder: nil, request: .create(workingDirectory: nil, command: nil, labels: [:]))
        defer { tearDown(tree) }
        let model = try #require(remote.remote)
        #expect(model.terminalID == nil)
        let content = try serverProcess(try split(tree, from: pane, kind: .processStatus, gate: true, selected: true))
        #expect(content.target == .followingTab(remote.id))
        #expect(model.hasTerminalIDWaitersForTesting)
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller)))
        #expect(!model.hasTerminalIDWaitersForTesting)
    }

    @Test func processStatusFromARemoteTabWithTheGateClosedShowsTheUnavailableState() throws {
        let (tree, pane, _) = try remoteTree()
        let made = try split(tree, from: pane, kind: .processStatus, gate: false)
        expectUnavailable(made, kind: .processStatus)
        #expect(made.source == .thisMac)
    }

    @Test func processStatusFromALocalTabWithTheGateOpenIsUnchanged() throws {
        let (tree, pane, tab) = localTree()
        defer { tearDown(tree) }
        let made = try split(tree, from: pane, kind: .processStatus, gate: true)
        #expect(made.source == .thisMac)
        let content = try #require(made.content as? ProcessStatusPaneContent)
        #expect(content.server == nil)
        #expect(content.target == .followingTab(tab.id))
    }

    @Test func processStatusFromAProcessStatusFollowingARemoteTabReadsTheServer() throws {
        let (tree, pane, remote) = try remoteTree()
        defer { tearDown(tree) }
        let process = try processStatusPane(in: tree, splitting: pane, following: remote.id)
        #expect(try serverProcess(try split(tree, from: process, kind: .processStatus, gate: true)).target == .followingTab(remote.id))
    }

    @Test func processStatusFromAServerProcessStatusCarriesItsTarget() throws {
        let (tree, pane, _) = localTree()
        defer { tearDown(tree) }
        let made = tree.splitPane(
            id: pane.id, direction: .horizontal, kind: .processStatus,
            contentFactory: { _ in ProcessStatusPaneContent(server: Self.server, target: .pinned(42), tabLookup: { _ in nil }, data: FakeRemoteData()) },
            source: .server(Self.server),
            isSessionSelected: false
        )
        let source = try #require(made)
        let inherited = SplitTree.inheritedSource(from: source, in: tree, tabLookup: lookup(tree))
        #expect(inherited.serverProcessTarget == .pinned(42))
        #expect(inherited.processTarget == nil)
        #expect(try serverProcess(try split(tree, from: source, kind: .processStatus, gate: true)).target == .pinned(42))
    }

    @Test func processStatusOnTheServerNeverFollowsATabOnAnotherMachine() throws {
        let (tree, pane, _) = localTree()
        defer { tearDown(tree) }
        let made = tree.splitPane(
            id: pane.id, direction: .horizontal, kind: .processStatus,
            contentFactory: { _ in ProcessStatusPaneContent(server: Self.server, target: nil, tabLookup: { _ in nil }, data: FakeRemoteData()) },
            source: .server(Self.server),
            isSessionSelected: false
        )
        let source = try #require(made)
        #expect(try serverProcess(try split(tree, from: source, kind: .processStatus, gate: true)).target == nil)
    }

    @Test(arguments: [PaneContentKind.processStatus, .systemMetrics])
    func viewsFromSystemMetricsWhoseFallbackTerminalIsRemoteReadTheServer(kind: PaneContentKind) throws {
        let (tree, pane, remote) = try remoteTree()
        defer { tearDown(tree) }
        let made = tree.splitPane(id: pane.id, direction: .horizontal, kind: .systemMetrics, contentFactory: { _ in nil }, isSessionSelected: false)
        let metrics = try #require(made)
        let view = try split(tree, from: metrics, kind: kind, gate: true)
        expectServerView(view, kind: kind)
        if kind == .processStatus {
            #expect(try serverProcess(view).target == .followingTab(remote.id))
        }
    }

    @Test func processStatusFromAServerGitStatusPaneReadsItsServer() throws {
        let (tree, pane, _) = localTree()
        defer { tearDown(tree) }
        let made = tree.splitPane(
            id: pane.id, direction: .horizontal, kind: .gitStatus,
            contentFactory: { _ in GitStatusPaneContent(directoryPath: "/srv/repo", server: Self.server) },
            isSessionSelected: false
        )
        let git = try #require(made)
        #expect(try serverProcess(try split(tree, from: git, kind: .processStatus, gate: true)).target == nil)
        expectUnavailable(try split(tree, from: git, kind: .processStatus), kind: .processStatus)
    }

    @Test func systemMetricsFromAServerSystemMetricsPaneKeepsItsServer() throws {
        let (tree, pane, _) = localTree()
        defer { tearDown(tree) }
        let made = tree.splitPane(
            id: pane.id, direction: .horizontal, kind: .systemMetrics,
            contentFactory: { _ in SystemMetricsPaneContent(server: Self.server, data: FakeRemoteData()) },
            source: .server(Self.server),
            isSessionSelected: false
        )
        let metrics = try #require(made)
        _ = try serverMetrics(try split(tree, from: metrics, kind: .systemMetrics, gate: true))
        #expect(try split(tree, from: metrics, kind: .systemMetrics).source == .thisMac)
    }

    @Test(arguments: [PaneContentKind.processStatus, .systemMetrics])
    func splittingFromTheUnavailablePaneWithTheGateOpenReadsTheServer(kind: PaneContentKind) throws {
        let (tree, pane, _) = try remoteTree()
        defer { tearDown(tree) }
        let unavailable = try split(tree, from: pane, kind: .gitStatus)
        expectServerView(try split(tree, from: unavailable, kind: kind, gate: true), kind: kind)
    }

    @Test(arguments: [PaneContentKind.processStatus, .systemMetrics])
    func explicitServerStillWinsForProcessStatusAndSystemMetrics(kind: PaneContentKind) throws {
        let (tree, pane, _) = try remoteTree()
        defer { tearDown(tree) }
        expectServerView(try split(tree, from: pane, kind: kind, source: .server(Self.other), gate: true), kind: kind, server: Self.other)
    }

    // MARK: - Read from a Process Status (#0899)

    /// A terminal Pane whose active Tab is a remote Tab on `server`; with
    /// `remoteActive: false` its local Tab stays active instead.
    private func remotePane(on server: RemoteServerRef = Self.server, remoteActive: Bool = true) throws -> (PaneRuntime, TabRuntime) {
        let pane = PaneRuntime(tabs: [localTab()])
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())
        let remote = try #require(pane.addRemoteTab(spec, select: remoteActive))
        return (pane, remote)
    }

    /// The Panes left to right; the first is focused, with no focus history.
    private func tree(_ panes: [PaneRuntime]) -> SplitTree {
        func node(_ rest: ArraySlice<PaneRuntime>) -> SplitTreeNode {
            let first = rest[rest.startIndex]
            guard rest.count > 1 else { return .leaf(first) }
            return .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: .leaf(first), right: node(rest.dropFirst()))
        }
        return SplitTree(root: node(panes[...]))
    }

    @Test func mostRecentTerminalTabOnAServerIsTheMostRecentlyFocusedRemotePaneOnIt() throws {
        let local = PaneRuntime(tabs: [localTab()])
        let (first, _) = try remotePane()
        let (second, secondTab) = try remotePane()
        let tree = tree([local, first, second])
        tree.focusedPaneID = second.id
        tree.focusedPaneID = local.id

        #expect(tree.mostRecentTerminalTab(on: .server(Self.server))?.id == secondTab.id)
    }

    @Test func mostRecentTerminalTabIgnoresAnotherServerAndInactiveRemoteTabs() throws {
        let (onOther, _) = try remotePane(on: Self.other)
        let (inactive, _) = try remotePane(remoteActive: false)
        let tree = tree([onOther, inactive])
        tree.focusedPaneID = inactive.id

        #expect(tree.mostRecentTerminalTab(on: .server(Self.server)) == nil)
        #expect(tree.mostRecentTerminalTab(on: .server(Self.other))?.id == onOther.activeTabID)
    }

    @Test func mostRecentTerminalTabOnThisMacSkipsRemoteTabs() throws {
        let (remote, _) = try remotePane()
        let local = PaneRuntime(tabs: [localTab()])
        let other = PaneRuntime(tabs: [localTab()])
        let tree = tree([other, local, remote])
        tree.focusedPaneID = local.id
        tree.focusedPaneID = remote.id

        #expect(tree.mostRecentTerminalTab(on: .thisMac)?.id == local.activeTabID)
    }

    @Test func mostRecentTerminalTabFallsBackToTreeOrderWithoutFocusHistory() throws {
        let local = PaneRuntime(tabs: [localTab()])
        let (first, firstTab) = try remotePane()
        let (second, _) = try remotePane()
        let tree = tree([local, first, second])
        #expect(tree.focusHistory.isEmpty)

        #expect(tree.mostRecentTerminalTab(on: .server(Self.server))?.id == firstTab.id)
        #expect(tree.mostRecentTerminalTab(on: .thisMac)?.id == local.activeTabID)
    }

    @Test func switchedProcessStatusContentToAServerFollowsItsMostRecentTerminal() throws {
        let local = PaneRuntime(tabs: [localTab()])
        let (remote, remoteTab) = try remotePane()
        let tree = tree([local, remote])
        let content = tree.switchedProcessStatusContent(to: .server(Self.server))
        defer { content.tearDown() }

        #expect(content.server == Self.server)
        #expect(content.target == .followingTab(remoteTab.id))
    }

    @Test func switchedProcessStatusContentToAServerWithNoTerminalShowsThePicker() throws {
        let (onOther, _) = try remotePane(on: Self.other)
        let tree = tree([PaneRuntime(tabs: [localTab()]), onOther])
        let content = tree.switchedProcessStatusContent(to: .server(Self.server))
        defer { content.tearDown() }

        #expect(content.server == Self.server)
        #expect(content.target == nil)
        #expect(content.hasNoSelection)
    }

    @Test func switchedProcessStatusContentToThisMacFollowsTheLocalTerminal() throws {
        let (remote, _) = try remotePane()
        let local = PaneRuntime(tabs: [localTab()])
        let tree = tree([remote, local])
        let content = tree.switchedProcessStatusContent(to: .thisMac)
        defer { content.tearDown() }

        #expect(content.server == nil)
        #expect(content.target == .followingTab(local.activeTabID))
    }
}

@MainActor
struct RemoteViewUnavailablePaneContentTests {
    @Test func lifecycleMovesThroughEveryPhaseWithoutWork() {
        let content = RemoteViewUnavailablePaneContent(kind: .gitStatus, server: RemoteServerRef(pin: "aa11bb22", name: "gordon"))
        content.setUp(visible: true)
        #expect(content.lifecyclePhase == .active)
        content.setVisible(false)
        #expect(content.lifecyclePhase == .suspended)
        content.tearDown()
        #expect(content.lifecyclePhase == .tornDown)
        content.tearDown()
        #expect(content.lifecyclePhase == .tornDown)
    }
}
