// ServersOwnMacCaptureTests.swift

import BattyXPCCore
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit

/// Saving a Session that opened on this Mac because this Mac is the Project's
/// server (#1165): its folders are in the Remote folder, read here.
@MainActor
struct ServersOwnMacCaptureTests {
    private let folders = [".", "src", "docs"]

    // MARK: - Fixtures

    private func fixture(keys: Set<String> = ["aa11"], plainSession: Bool = false) async throws -> RemoteProjectFixture {
        let f = try RemoteProjectFixture(plainSession: plainSession, remoteViews: true, localKeyHashes: { keys })
        await f.directory.refreshLocalServerKeys()
        try makeFolders(f, "served")
        return f
    }

    private func served(_ f: RemoteProjectFixture) -> String { f.base.path + "/served" }

    private func makeFolders(_ f: RemoteProjectFixture, _ root: String) throws {
        for sub in ["src", "docs", "repo"] {
            try FileManager.default.createDirectory(at: f.base.appendingPathComponent(root).appendingPathComponent(sub), withIntermediateDirectories: true)
        }
    }

    /// The fixture's Project with its Remote folder in `served`.
    @discardableResult
    private func store(_ f: RemoteProjectFixture, root: String = "", _ change: (inout Project) -> Void = { _ in }) throws -> Project {
        var project = f.project
        project.rootPath = root
        project.remote?.rootPath = served(f)
        change(&project)
        try f.store.projectStore.upsert(project)
        return try #require(f.store.projectStore.project(id: project.id))
    }

    /// Opens the Project and checks that its Tabs are in `served` here.
    private func open(_ f: RemoteProjectFixture) throws -> SessionRuntime {
        let session = try f.open()
        #expect(terminals(session).allSatisfy { !$0.isRemote })
        #expect(terminals(session).compactMap { SessionProjectCapture.workingDirectory(of: $0) } == [served(f), served(f) + "/src", served(f) + "/docs"])
        return session
    }

    /// As right after launch, with this Mac paired with itself, so nothing
    /// says that the Project's server is this Mac.
    private func forgetKey(_ f: RemoteProjectFixture) {
        f.directory.clear()
        f.directory.replace(with: [RemoteProjectFixture.gordon])
        #expect(f.directory.localServerKeyHashes.isEmpty)
    }

    private func terminals(_ session: SessionRuntime) -> [TabRuntime] {
        session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs)
    }

    private func update(_ store: AppStateStore, _ session: SessionRuntime) throws -> ProjectDraft {
        SaveSessionAsProject.draft(for: session, destination: .update(try #require(session.projectID)), store: store)
    }

    private func expectKept(_ draft: ProjectDraft, sourceLocation: SourceLocation = #_sourceLocation) {
        let saved = draft.makeProject()
        #expect(tabFolders(saved) == folders, sourceLocation: sourceLocation)
        #expect(repositories(saved) == ["repo"], sourceLocation: sourceLocation)
        #expect(draft.captureNotes.isEmpty, sourceLocation: sourceLocation)
    }

    private func tabFolders(_ project: Project) -> [String] { project.layout.panes.flatMap(\.tabs).map(\.workingDirectory) }

    private func repositories(_ project: Project) -> [String?] {
        project.layout.panes.filter { $0.kind == .gitStatus }.map(\.repositoryPath)
    }

    // MARK: - The three ways to save

    @Test(arguments: [false, true]) func updateKeepsTheFolders(hasLocalFolder: Bool) async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        try store(f, root: hasLocalFolder ? f.localRoot.path : "")
        let session = try open(f)
        #expect(session.remoteOverride == nil && session.remoteHome == nil)
        expectKept(try update(f.store, session))
    }

    @Test func editFromSessionKeepsTheFolders() async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        let project = try store(f)
        let session = try open(f)
        let outcome = await f.store.editProjectForXPC(ProjectWriteRequest(target: project.name, layout: .fromSession(session.id)))
        guard case .success(let reply) = outcome else { Issue.record("\(outcome)"); return }
        let saved = try #require(f.store.projectStore.project(id: project.id))
        #expect(tabFolders(saved) == folders)
        #expect(repositories(saved) == ["repo"])
        #expect(!reply.warnings.contains { $0.contains("folder") }, "\(reply.warnings)")
    }

    @Test func copyFromCurrentSessionKeepsTheFolders() async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        let project = try store(f)
        let session = try open(f)
        let copy = SaveSessionAsProject.copy(of: session, into: ProjectDraft(stored: project), store: f.store)
        #expect(copy.capture.layout.panes.flatMap(\.tabs).map(\.workingDirectory) == folders)
        #expect(copy.capture.layout.panes[1].repositoryPath == "repo")
        #expect(copy.capture.notes.isEmpty)
        #expect(copy.capture.rootPath == Project.noLocalFolderPath)
    }

    // MARK: - After a relaunch, and without a record

    @Test func aRelaunchKeepsTheFoldersBeforeTheKeyIsKnown() async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        let project = try store(f)
        let opened = try open(f)
        let landed = try #require(opened.landedHere)
        #expect(landed == project.remote)
        let file = try HostLayoutSnapshot.capture(windows: f.store.windows) { _ in nil }.encoded()
        let snapshot: HostLayoutSnapshot = try #require(HostLayoutSnapshot.decode(file))
        let relaunched = AppStateStore(
            preferences: f.defaults, projectsFileURL: f.base.appendingPathComponent("projects.json"),
            featureFlags: f.store.featureFlags,
            layoutSnapshot: snapshot)
        forgetKey(f)
        relaunched.remoteServerDirectory = f.directory
        let session = try #require(relaunched.windows.flatMap(\.sessions).first { $0.projectID == project.id })
        #expect(session.landedHere == landed)
        expectKept(try update(relaunched, session))
    }

    @Test(arguments: [true, false]) func aSessionWithoutARecordKeepsTheFolders(keyIsKnown: Bool) async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        try store(f)
        let session = try open(f)
        session.landedHere = nil
        if !keyIsKnown { forgetKey(f) }
        expectKept(try update(f.store, session))
    }

    /// With Remote Terminals turned off since, the Project opens in its own
    /// folder on this Mac, but the Session is still in the Remote folder.
    @Test func turningRemoteTerminalsOffKeepsTheFolders() async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        try makeFolders(f, "Batty")
        try store(f, root: f.localRoot.path)
        let session = try open(f)
        f.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(!f.store.remoteTerminalsEnabled)
        expectKept(try update(f.store, session))
    }

    // MARK: - One-offs and changes since the open

    @Test func aOneOffOnThisMacsOwnServerKeepsItsFolders() async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        try makeFolders(f, "Batty")
        let project = try store(f, root: f.localRoot.path) {
            $0.remote = nil
            $0.opensOn = .thisMac
        }
        let oneOff = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: served(f))
        let session = try f.store.openProject(id: project.id, onServer: oneOff, contentFactory: nil).session
        #expect(terminals(session).first?.terminal.configuration.workingDirectory == served(f))
        #expect(session.landedHere == oneOff)
        #expect(session.remoteOverride == nil)
        expectKept(try update(f.store, session))
    }

    @Test(arguments: [true, false]) func aMovedRemoteFolderIsMeasuredFromTheNewOne(keyIsKnown: Bool) async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        try store(f)
        let session = try open(f)
        if !keyIsKnown { forgetKey(f) }
        try store(f) { $0.remote?.rootPath = f.base.path }
        let parent = try update(f.store, session)
        #expect(tabFolders(parent.makeProject()) == ["served", "served/src", "served/docs"])
        #expect(repositories(parent.makeProject()) == ["served/repo"])
        #expect(parent.captureNotes.isEmpty)

        try store(f) { $0.remote?.rootPath = served(f) + "/src" }
        let child = try update(f.store, session)
        #expect(tabFolders(child.makeProject()) == [".", ".", "."])
        #expect(Set(child.captureNotes.keys) == [.tabDirectory(slot: 0, tab: 0), .tabDirectory(slot: 2, tab: 0), .repository(slot: 1)])
    }

    @Test func changingTheServerOrOpenOnKeepsTheFolders() async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        try store(f)
        let session = try open(f)
        try store(f, root: f.localRoot.path) { $0.opensOn = .thisMac }
        expectKept(try update(f.store, session))
        try store(f, root: f.localRoot.path) { $0.remote = ProjectRemote(serverKeyHash: "bb22", serverName: "rimu", rootPath: "/srv/other") }
        expectKept(try update(f.store, session))
    }

    @Test func aFolderUnderTheStoredRootIsStillKept() async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        try makeFolders(f, "Batty")
        let project = try store(f, root: f.localRoot.path)
        let session = try open(f)
        let tab = TabRuntime(workingDirectory: f.localRoot.path + "/docs", hostBridgeFactory: .disabled)
        session.tree.root = .leaf(PaneRuntime(tabs: [terminals(session)[1], tab]))
        #expect(f.store.localRoots(of: session, for: project) == [served(f), f.localRoot.path])
        let draft = try update(f.store, session)
        #expect(tabFolders(draft.makeProject()) == ["src", "docs"])
        #expect(draft.captureNotes.isEmpty)
    }

    // MARK: - What doesn't change

    @Test func ordinaryAndMirroredProjectsHaveOneRoot() async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        try makeFolders(f, "Batty")
        let local = try store(f, root: f.localRoot.path) {
            $0.remote = nil
            $0.opensOn = .thisMac
        }
        let ordinary = try f.open()
        #expect(ordinary.landedHere == nil)
        #expect(f.store.localRoots(of: ordinary, for: local) == [f.localRoot.path])

        let mirrored = try store(f, root: served(f))
        let session = try f.store.openProject(id: mirrored.id, mode: .openNew, contentFactory: nil).session
        #expect(session.landedHere != nil)
        #expect(f.store.localRoots(of: session, for: mirrored) == [served(f)])
    }

    /// Opens the Project in its own folder here, then moves one Tab to a folder
    /// that only the Remote folder contains: it is reset, with its note.
    private func expectOwnFolderOnly(_ f: RemoteProjectFixture, _ project: Project) throws {
        let session = try f.open()
        #expect(session.landedHere == nil)
        #expect(terminals(session).compactMap { SessionProjectCapture.workingDirectory(of: $0) } == [f.localRoot.path, f.localRoot.path + "/src", f.localRoot.path + "/docs"])
        let elsewhere = TabRuntime(workingDirectory: served(f) + "/src", hostBridgeFactory: .disabled)
        session.tree.root = .leaf(PaneRuntime(tabs: [terminals(session)[1], elsewhere]))
        #expect(f.store.localRoots(of: session, for: project) == [f.localRoot.path])
        let draft = try update(f.store, session)
        #expect(tabFolders(draft.makeProject()) == ["src", "."])
        #expect(draft.captureNotes[.tabDirectory(slot: 0, tab: 1)] != nil)
    }

    /// The key is not known, this Mac's own, and another Mac's.
    @Test(arguments: [[], ["aa11"], ["dd44"]] as [Set<String>]) func localProjectWithARemote(keys: Set<String>) async throws {
        let f = try await fixture(keys: keys)
        defer { f.tearDown() }
        try makeFolders(f, "Batty")
        let project = try store(f, root: f.localRoot.path) {
            $0.opensOn = .thisMac
            $0.remote?.rootPath = f.base.path
        }
        try expectOwnFolderOnly(f, project)
    }

    @Test func gateClosedLocalFolder() async throws {
        let f = try await fixture(keys: [])
        defer { f.tearDown() }
        try makeFolders(f, "Batty")
        f.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let project = try store(f, root: f.localRoot.path) { $0.remote?.rootPath = f.base.path }
        try expectOwnFolderOnly(f, project)
    }

    @Test func anotherMacsRemoteFolderIsNotUsedHere() async throws {
        let f = try await fixture(keys: ["dd44"], plainSession: true)
        defer { f.tearDown() }
        let project = try store(f, root: f.localRoot.path)
        let session = try #require(f.store.windows.first?.sessions.first)
        session.tree.root = .leaf(PaneRuntime(tabs: [TabRuntime(workingDirectory: served(f) + "/src", hostBridgeFactory: .disabled)]))
        session.linkProject(id: project.id, symbol: nil, symbolName: nil)
        #expect(f.store.localRoots(of: session, for: project) == [f.localRoot.path])
        let draft = try update(f.store, session)
        #expect(tabFolders(draft.makeProject()) == ["."])
        #expect(draft.captureNotes[.tabDirectory(slot: 0, tab: 0)] != nil)
        let opened = try f.store.openProject(id: project.id, mode: .openNew, contentFactory: nil).session
        #expect(terminals(opened).allSatisfy { $0.isRemote })
        #expect(opened.landedHere == nil)
    }

    // MARK: - A new Project (#1172)

    /// A plain Session with Tabs in `folders`, and Git Status in the last one.
    private func plainSession(_ f: RemoteProjectFixture, _ folders: [String]) throws -> SessionRuntime {
        let session = try #require(f.store.windows.first?.sessions.first)
        let content = GitStatusPaneContent(directoryPath: folders[folders.count - 1])
        session.tree.root = .split(
            id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5),
            left: .leaf(PaneRuntime(tabs: folders.map { TabRuntime(workingDirectory: $0, hostBridgeFactory: .disabled) })),
            right: .leaf(PaneRuntime(kind: .gitStatus, isSessionSelected: false, contentFactory: { _ in content })))
        return session
    }

    private func create(_ f: RemoteProjectFixture, from session: SessionRuntime, root: String, remote: Bool = true) async throws -> (saved: Project, warnings: [String]) {
        var request = ProjectWriteRequest(name: "Fresh", rootPath: root, layout: .fromSession(session.id))
        if remote {
            request.remoteServer = "gordon"
            request.remoteRoot = served(f)
            request.opensOn = "remote"
        }
        let outcome = await f.store.createProjectForXPC(request)
        guard case .success(let reply) = outcome else { throw CLIFailure(description: "\(outcome)") }
        return (try #require(f.store.projectStore.project(id: reply.id)), reply.warnings)
    }

    private struct CLIFailure: Error, CustomStringConvertible { let description: String }

    /// The issue's steps.
    @Test func aNewProjectOnThisMacsOwnServerIsMeasuredFromTheRemoteFolder() async throws {
        let f = try await fixture(plainSession: true)
        defer { f.tearDown() }
        try makeFolders(f, "other")
        let session = try plainSession(f, [served(f), served(f) + "/src"])
        let (saved, warnings) = try await create(f, from: session, root: f.base.path + "/other")
        #expect(saved.rootPath == f.base.path + "/other")
        #expect(tabFolders(saved) == [".", "src"])
        #expect(repositories(saved) == ["src"])
        #expect(!warnings.contains { $0.contains("folder") }, "\(warnings)")
        let opened = try f.store.openProject(id: saved.id, mode: .openNew, contentFactory: nil).session
        #expect(terminals(opened).compactMap { SessionProjectCapture.workingDirectory(of: $0) } == [served(f), served(f) + "/src"])
    }

    /// The Remote folder contains the root, so the order shows.
    @Test func aNewProjectWithTheKeyUnknownTriesTheRootFirst() async throws {
        let f = try await fixture(keys: [], plainSession: true)
        defer { f.tearDown() }
        let session = try plainSession(f, [served(f) + "/src/a", served(f) + "/docs"])
        let (saved, warnings) = try await create(f, from: session, root: served(f) + "/src")
        #expect(tabFolders(saved) == ["a", "docs"])
        #expect(repositories(saved) == ["docs"])
        #expect(!warnings.contains { $0.contains("outside") }, "\(warnings)")
    }

    @Test func aNewProjectOnAnotherServerIsMeasuredFromPathOnly() async throws {
        let f = try await fixture(keys: ["dd44"], plainSession: true)
        defer { f.tearDown() }
        try makeFolders(f, "other")
        let session = try plainSession(f, [f.base.path + "/other/src", served(f) + "/src"])
        let (saved, warnings) = try await create(f, from: session, root: f.base.path + "/other")
        #expect(tabFolders(saved) == ["src", "."])
        #expect(repositories(saved) == [nil])
        #expect(warnings.contains { $0.hasPrefix("layout.panes[0].tabs[1].cwd: ") })
    }

    @Test func aNewLocalProjectHasOneRoot() async throws {
        let f = try await fixture(plainSession: true)
        defer { f.tearDown() }
        try makeFolders(f, "other")
        let session = try plainSession(f, [f.base.path + "/other/src", served(f) + "/src"])
        let (saved, _) = try await create(f, from: session, root: f.base.path + "/other", remote: false)
        #expect(tabFolders(saved) == ["src", "."])
        #expect(f.store.localRoots(forNew: saved, from: session) == [f.base.path + "/other"])
    }

    /// The same in the Project Editor, in each order of the choices.
    @Test(arguments: [true, false]) func choosingThisMacAsTheServerMeasuresAgain(opensOnFirst: Bool) async throws {
        let f = try await fixture(plainSession: true)
        defer { f.tearDown() }
        try makeFolders(f, "other")
        let session = try plainSession(f, [f.base.path + "/other", served(f) + "/src"])
        let model = ProjectEditorViewModel(
            store: f.store.projectStore, folders: .allPresent(), suggestName: { _ in nil }, featureFlags: f.store.featureFlags,
            remoteServers: { f.directory.servers }, remoteGateOpen: { true })
        ProjectEditorWindowController.connectSaves(of: model, to: f.store)
        model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .newProject, store: f.store, nameForRoot: { _ in nil })))
        #expect(model.panes[0].tabs.map(\.workingDirectory) == [".", "."])
        model.setRemoteServer(pin: "aa11")
        if opensOnFirst { model.setOpensOn(.remote) }
        model.setRemoteRoot(served(f))
        if !opensOnFirst { model.setOpensOn(.remote) }
        #expect(model.panes[0].tabs.map(\.workingDirectory) == [".", "src"])
        #expect(model.panes[1].repositoryPath == "src")
        #expect(model.draft?.captureNotes.isEmpty == true)
        model.setOpensOn(.thisMac)
        #expect(model.panes[0].tabs.map(\.workingDirectory) == [".", "."])
        #expect(model.draft?.captureNotes.count == 2)
    }

    // MARK: - Startup commands and links

    @Test func restoredCommandsSettleOnTheServersOwnMac() async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        let project = try store(f) { project in
            project.layout.root = project.layout.root.mappingPanes { slot, pane in
                var pane = pane
                for index in pane.tabs.indices { pane.tabs[index].startupCommand = "echo \(slot).\(index)" }
                return pane
            }
        }
        let session = try open(f)
        forgetKey(f)
        for tab in terminals(session) {
            tab.projectStartupCommand = nil
            tab.startupCommandRecord = .notRecorded
            tab.projectBackgroundSeed = nil
        }
        f.store.settleRestoredStartupCommands(of: session, from: project)
        #expect(terminals(session).map(\.projectStartupCommand) == ["echo 0.0", "echo 0.1", "echo 2.0"])
        #expect(terminals(session).allSatisfy { $0.startupCommandRecord == .sure })
    }

    @Test func linkingToAnotherProjectForgetsTheRecord() async throws {
        let f = try await fixture()
        defer { f.tearDown() }
        try store(f)
        let session = try open(f)
        #expect(session.landedHere != nil)
        let other = Project(name: "Other", rootPath: f.base.path, symbol: .hammer)
        try f.store.projectStore.upsert(other)
        #expect(f.store.localRoots(of: session, for: other) == [f.base.path])
        f.store.linkSession(ProjectSessionSource(sessionID: session.id, paneIDs: [:], tabIDs: [:]), to: other)
        #expect(session.projectID == other.id)
        #expect(session.landedHere == nil)
    }
}
