// SplitTreeRemoteSourceTests.swift

import BelfryProtocol
import Foundation
import Testing
@testable import BattyKit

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
        source: PaneSource = .thisMac, gate: Bool = false, selected: Bool = false
    ) throws -> PaneRuntime {
        try #require(tree.splitPane(id: pane.id, direction: .horizontal, kind: kind, processStatusPid: pid, path: path,
                                    source: source, remoteViewsGateOpen: gate, isSessionSelected: selected))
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

    @Test func terminalSplitFromARemoteTabIsUnchanged() throws {
        let (tree, pane, _) = try remoteTree()
        let newPane = tree.splitFocusedPane(direction: .vertical, inheritingFrom: pane)
        #expect(newPane.kind == .terminal)
        #expect(newPane.activeTab?.terminal.configuration.workingDirectory == Self.remoteFolder)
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

    @Test func effectiveSplitSourceIsTheInheritedServerOnlyForAGateOpenGitStatus() throws {
        let (tree, pane, _) = try remoteTree()
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .gitStatus, remoteViewsGateOpen: true) == .server(Self.server))
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .gitStatus, remoteViewsGateOpen: false) == .thisMac)
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .gitStatus, path: "/x", remoteViewsGateOpen: true) == .thisMac)
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .processStatus, remoteViewsGateOpen: true) == .thisMac)
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .gitStatus, source: .server(Self.other), remoteViewsGateOpen: true) == .server(Self.other))

        let (localTree, localPane, _) = localTree()
        #expect(localTree.effectiveSplitSource(forPaneID: localPane.id, kind: .gitStatus, remoteViewsGateOpen: true) == .thisMac)
        #expect(localTree.effectiveSplitSource(forPaneID: UUID(), kind: .gitStatus, remoteViewsGateOpen: true) == nil)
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
