// SplitTreeRemoteSourceTests.swift

import Foundation
import Testing
@testable import BattyKit

@MainActor
struct SplitTreeRemoteSourceTests {
    static let server = RemoteServerRef(pin: "aa11bb22", name: "gordon")
    static let localFolder = "/Users/test/Developer/LocalRepo"
    static let remoteFolder = "/home/me/remote-repo"

    private func remoteSpec() -> RemoteTabSpec {
        RemoteTabSpec(server: Self.server, request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())
    }

    private func localTab(folder: String? = Self.localFolder) -> TabRuntime {
        TabRuntime(workingDirectory: folder, hostBridgeFactory: .disabled)
    }

    /// A tree whose only Pane holds a local Tab and, active, a remote Tab at
    /// `remoteFolder`. With `keepLocal: false` the local Tab is removed.
    private func remoteTree(keepLocal: Bool = false, remoteFolder: String? = Self.remoteFolder) throws -> (SplitTree, PaneRuntime, TabRuntime) {
        let local = localTab()
        let pane = PaneRuntime(tabs: [local])
        let remote = try #require(pane.addRemoteTab(remoteSpec()))
        remote.terminal.configuration.workingDirectory = remoteFolder
        if !keepLocal { pane.removeTab(id: local.id) }
        return (SplitTree(root: .leaf(pane)), pane, remote)
    }

    private func localTree() -> (SplitTree, PaneRuntime, TabRuntime) {
        let tab = localTab()
        let pane = PaneRuntime(tabs: [tab])
        return (SplitTree(root: .leaf(pane)), pane, tab)
    }

    private func split(_ tree: SplitTree, from pane: PaneRuntime, kind: PaneContentKind, pid: Int32? = nil, path: String? = nil) throws -> PaneRuntime {
        try #require(tree.splitPane(id: pane.id, direction: .horizontal, kind: kind, processStatusPid: pid, path: path, isSessionSelected: false))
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
