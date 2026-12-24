// CopyRemoteSessionTests.swift

import BattyXPCCore
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit

/// "Copy from current Session" for a Session with terminals on a Paired
/// Server (#1056), through the Project Editor's own closure.
@MainActor
struct CopyRemoteSessionTests {
    private static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    private static let rimu = RemoteServerRef(pin: "bb22", name: "rimu")
    private static let mixedNote = "This Session has terminals on more than one computer, so no server is filled in and its Tabs open on this Mac. To open them all on one server, choose it here."

    // MARK: - Fixtures

    private final class NameCalls { var roots: [String] = [] }

    private func fixture(optIn: Bool = true, servers: [GatewayPairedServer] = [RemoteProjectFixture.gordon, RemoteProjectOpenTests.rimu]) throws -> RemoteProjectFixture {
        let f = try RemoteProjectFixture(optIn: optIn, plainSession: true, remoteViews: true, servers: servers)
        for folder in ["typed/web", "typed/api"] {
            try FileManager.default.createDirectory(at: f.base.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        return f
    }

    private func remoteTab(_ folder: String?, on server: RemoteServerRef = gordon, title: String? = nil) -> TabRuntime {
        let request = RemoteTerminalRequest.create(workingDirectory: nil, command: nil, labels: [:], tags: [])
        let tab = TabRuntime(titleOverride: title, remote: RemoteTabSpec(server: server, request: request, channel: FakeRemoteChannel(), clock: TestClock()))
        if let folder { tab.applyReportedWorkingDirectory(folder) }
        return tab
    }

    private func localTab(_ folder: String) -> TabRuntime {
        TabRuntime(workingDirectory: folder, hostBridgeFactory: .disabled)
    }

    private func view(_ kind: PaneContentKind, _ content: any PaneContentLifecycle) -> PaneRuntime {
        PaneRuntime(kind: kind, source: .server(Self.gordon), isSessionSelected: false, contentFactory: { _ in content })
    }

    @discardableResult
    private func select(_ f: RemoteProjectFixture, _ panes: [PaneRuntime]) throws -> SessionRuntime {
        let session = try #require(f.store.defaultTargetWindow()?.selectedSession)
        let nodes = panes.map(SplitTreeNode.leaf)
        session.tree.root = nodes.dropFirst().reduce(nodes[0]) {
            .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: $0, right: $1)
        }
        session.tree.focusedPaneID = panes[0].id
        session.title = "Not this name"
        return session
    }

    @discardableResult
    private func select(_ f: RemoteProjectFixture, tabs: [TabRuntime]) throws -> SessionRuntime {
        try select(f, [PaneRuntime(tabs: tabs)])
    }

    /// Two Tabs, a Git Status and a System Metrics Pane on gordon.
    @discardableResult
    private func selectServerSession(_ f: RemoteProjectFixture) throws -> SessionRuntime {
        try select(f, [
            PaneRuntime(tabs: [remoteTab("/srv/app/web", title: "build"), remoteTab("/srv/app/api")]),
            view(.gitStatus, GitStatusPaneContent(directoryPath: "/srv/app/repo", server: Self.gordon, data: f.data)),
            view(.systemMetrics, SystemMetricsPaneContent(server: Self.gordon, data: f.data)),
        ])
    }

    private func model(_ f: RemoteProjectFixture, names: NameCalls = NameCalls()) -> ProjectEditorViewModel {
        let model = ProjectEditorViewModel(
            store: f.store.projectStore, suggestName: { names.roots.append($0); return nil },
            copySession: SaveSessionAsProject.copyingInOneTurn(ProjectEditorWindowController.copySession(in: f.store)),
            featureFlags: f.store.featureFlags,
            remoteServers: { f.directory.servers }, remoteGateOpen: { f.store.remoteTerminalsEnabled },
            viewsReadServers: { f.store.projectViewsReadServers }, isAnotherServer: { f.store.isAnotherServer(pin: $0) })
        ProjectEditorWindowController.connectSaves(of: model, to: f.store)
        return model
    }

    /// A new draft with nothing at its default but the layout.
    private func newDraft(_ f: RemoteProjectFixture, root: String? = nil, remote: ProjectRemote? = nil, opensOn: ProjectOpensOn = .thisMac, names: NameCalls = NameCalls()) -> ProjectEditorViewModel {
        let model = model(f, names: names)
        model.requestNewProject()
        model.setRootPath(root ?? f.base.path + "/typed")
        model.setName("Mine")
        model.setColor(.pink)
        model.setSymbol(.hammer)
        model.setShared(true)
        if let remote {
            model.setRemoteServer(pin: remote.serverKeyHash)
            model.setRemoteRoot(remote.rootPath)
            model.setOpensOn(opensOn)
        }
        names.roots = []
        return model
    }

    /// Copies, and checks that only the layout, the Remote rows and `root`
    /// changed in the draft, and nothing in the store.
    private func copy(
        _ f: RemoteProjectFixture, _ model: ProjectEditorViewModel, remote: ProjectRemote?, opensOn: ProjectOpensOn, root: String? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let stored = f.store.projectStore.projects
        var expected = try #require(model.draft?.makeProject(), sourceLocation: sourceLocation)
        #expect(model.copyFromCurrentSession(confirmDiscard: true) == .applied, sourceLocation: sourceLocation)
        let draft = try #require(model.draft, sourceLocation: sourceLocation)
        expected.layout = draft.makeProject().layout
        expected.remote = remote
        expected.opensOn = opensOn
        if let root { expected.rootPath = root }
        #expect(draft.makeProject() == expected, sourceLocation: sourceLocation)
        #expect(draft.sessionSource == nil, sourceLocation: sourceLocation)
        #expect(f.store.projectStore.projects == stored, sourceLocation: sourceLocation)
    }

    private func folders(_ model: ProjectEditorViewModel) -> [String] {
        model.panes.flatMap(\.tabs).map(\.workingDirectory)
    }

    private static func folder(_ path: String, on server: RemoteServerRef = gordon) -> ProjectRemote {
        ProjectRemote(serverKeyHash: server.pin, serverName: server.name, rootPath: path)
    }

    // MARK: - No Remote in the draft

    @Test func aNewDraftTakesTheServer() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try selectServerSession(f)
        let model = newDraft(f)
        try copy(f, model, remote: Self.folder("/srv/app"), opensOn: .remote)
        #expect(model.panes == [
            ProjectPane(kind: .terminal, tabs: [ProjectTab(title: "build", workingDirectory: "web"), ProjectTab(workingDirectory: "api")], activeTab: 0),
            ProjectPane(kind: .gitStatus, repositoryPath: "repo"), ProjectPane(kind: .systemMetrics),
        ])
        #expect(model.validate().warnings.isEmpty && model.validate().errors.isEmpty)
    }

    @Test func copyLeavesAnEmptyRootEmptyWithARemote() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try select(f, tabs: [remoteTab("/Users/ann/dev/app/web"), remoteTab("/Users/ann/dev/app/api")])
        let names = NameCalls()
        let filled = newDraft(f, root: "", names: names)
        try copy(f, filled, remote: Self.folder("/Users/ann/dev/app"), opensOn: .remote)
        #expect(folders(filled) == ["web", "api"])
        #expect(filled.draft?.rootNeedsChoosing == false)

        let own = newDraft(f, root: "", remote: Self.folder("/Users/ann/dev"), opensOn: .remote, names: names)
        try copy(f, own, remote: Self.folder("/Users/ann/dev"), opensOn: .remote)
        #expect(folders(own) == ["app/web", "app/api"])
        #expect(names.roots.isEmpty)
    }

    /// A captured draft whose root is only the home folder, standing in.
    private func placeholderDraft(_ f: RemoteProjectFixture) -> ProjectEditorViewModel {
        let model = model(f)
        var draft = ProjectDraft(name: "Captured", rootPath: NSHomeDirectory(), color: .pink, symbol: .hammer)
        draft.rootNeedsChoosing = true
        model.requestNavigation(.newDraft(draft))
        return model
    }

    @Test func copyingAServerSessionDropsThePlaceholderRoot() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try select(f, [
            PaneRuntime(tabs: [remoteTab("/srv/app/web"), remoteTab("/srv/app/api")]),
            PaneRuntime(kind: .gitStatus, isSessionSelected: false, contentFactory: { _ in GitStatusPaneContent(directoryPath: NSHomeDirectory() + "/dev/other") }),
        ])
        let model = placeholderDraft(f)
        try copy(f, model, remote: Self.folder("/srv/app"), opensOn: .remote, root: "")
        #expect(model.draft?.rootNeedsChoosing == false)
        #expect(folders(model) == ["web", "api"])
        #expect(model.panes.last?.repositoryPath == nil, "nothing is measured from the placeholder")
        model.setOpensOn(.thisMac)
        #expect(model.validate().warnings[.root] == "There is no folder on this Mac. Batty asks for one when the Project opens here.")
        let saved = try #require(model.save())
        #expect(saved.rootPath == "")
        #expect(f.store.projectStore.project(id: saved.id)?.rootPath == "")
        #expect(saved.syncRecord(home: NSHomeDirectory()).rootPath == Project.noLocalFolderPath)
    }

    @Test func copyingWithoutAServerKeepsThePlaceholderAnError() throws {
        let f = try fixture()
        defer { f.tearDown() }
        for tabs in [[localTab(NSHomeDirectory() + "/dev/app")], [localTab(NSHomeDirectory() + "/dev/app"), remoteTab("/srv/app")]] {
            try select(f, tabs: tabs)
            let model = placeholderDraft(f)
            try copy(f, model, remote: nil, opensOn: .thisMac)
            #expect(model.draft?.rootNeedsChoosing == true)
            #expect(model.validate().errors[.root]?.hasPrefix("Batty could not tell") == true)
            #expect(model.save() == nil)
            #expect(folders(model).allSatisfy { $0 == "." }, "nothing is measured from the placeholder")
        }
    }

    /// The Session's server is known and its folder is not, so the matching
    /// folder here would be the home folder.
    @Test func aRelativeRootNeverBecomesTheHomeFolder() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try select(f, tabs: [remoteTab(nil)])
        let model = newDraft(f, root: "typed")
        try copy(f, model, remote: Self.folder(""), opensOn: .remote, root: "")
        #expect(model.draft?.rootNeedsChoosing == false)
        model.setRemoteRoot("/srv/app")
        #expect(model.save()?.rootPath == "")
    }

    @Test func aMixedSessionFillsInNothing() throws {
        let f = try fixture()
        defer { f.tearDown() }
        for tabs in [[localTab(f.base.path + "/typed/web"), remoteTab("/srv/app")], [remoteTab("/srv/app"), remoteTab("/srv/app", on: Self.rimu)]] {
            try select(f, tabs: tabs)
            let model = newDraft(f)
            try copy(f, model, remote: nil, opensOn: .thisMac)
            #expect(model.validate().warnings[.remoteServer] == Self.mixedNote)
        }
    }

    /// `typed/web` is also a folder on this Mac.
    @Test func copyFromCurrentSessionNamesRemoteTabs() throws {
        let f = try fixture()
        defer { f.tearDown() }
        let typed = f.base.path + "/typed"
        try select(f, tabs: [localTab(typed + "/api"), remoteTab(typed + "/web", title: "there"), remoteTab("/opt/x")])
        let model = newDraft(f)
        try copy(f, model, remote: nil, opensOn: .thisMac)
        #expect(folders(model) == ["api", ".", "."])
        #expect(model.validate().warnings == [
            .remoteServer: Self.mixedNote,
            .tabDirectory(slot: 0, tab: 1): CaptureTextTests.tabServer, .tabDirectory(slot: 0, tab: 2): CaptureTextTests.tabServer,
        ])
    }

    @Test func gateOffOrUnpairedFillsInNothing() throws {
        for f in [try fixture(optIn: false), try fixture(servers: [RemoteProjectOpenTests.rimu])] {
            defer { f.tearDown() }
            try selectServerSession(f)
            let model = newDraft(f)
            try copy(f, model, remote: nil, opensOn: .thisMac)
            #expect(model.panes.map(\.kind) == [.terminal])
            #expect(model.validate().warnings[.remoteServer] == nil)
        }
    }

    @Test func aStoredProjectWithNoServerIsFilledInAndSaysSo() throws {
        let f = try fixture()
        defer { f.tearDown() }
        var project = f.project
        project.rootPath = f.base.path + "/typed"
        project.remote = nil
        project.opensOn = .thisMac
        project.color = .pink
        project.isShared = true
        try f.store.projectStore.upsert(project)
        let stored = try #require(f.store.projectStore.project(id: project.id))
        let model = model(f)
        model.requestSelect(stored.id)

        try selectServerSession(f)
        try copy(f, model, remote: Self.folder("/srv/app"), opensOn: .remote)
        #expect(model.validate().warnings == [.remoteServer: "Server, the folder there and Open on were filled in from this Session, whose terminals are on gordon."])
        model.setRemoteServer(pin: nil)
        #expect(model.draft?.opensOn == .thisMac)
        #expect(model.validate().warnings[.remoteServer] == nil)
        model.revert()
        #expect(model.draft == ProjectDraft(stored: stored))
        #expect(f.store.projectStore.project(id: stored.id) == stored)

        try select(f, tabs: [remoteTab(nil)])
        try copy(f, model, remote: Self.folder(""), opensOn: .remote)
        #expect(model.validate().warnings[.remoteServer] == "Server and Open on were filled in from this Session, whose terminals are on gordon.")
        #expect(model.validate().errors == [.remoteFolder: "Enter the folder on gordon."])
        #expect(f.store.projectStore.project(id: stored.id) == stored)
    }

    // MARK: - A Remote in the draft

    @Test func theDraftsOwnServerKeepsItsRows() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try selectServerSession(f)
        for opensOn in [ProjectOpensOn.remote, .thisMac] {
            let model = newDraft(f, remote: Self.folder("/srv"), opensOn: opensOn)
            try copy(f, model, remote: Self.folder("/srv"), opensOn: opensOn)
            #expect(folders(model) == ["app/web", "app/api"])
            #expect(model.panes.map(\.kind) == [.terminal, .gitStatus, .systemMetrics])
            #expect(model.panes.compactMap(\.repositoryPath) == ["app/repo"])
            #expect(model.draft?.captureNotes.isEmpty == true)
            #expect(model.validate().warnings[.opensOn] == (opensOn == .remote ? nil : "2 Tabs and 2 views from gordon will open on this Mac."))
        }
    }

    @Test func anotherServerKeepsTheChoice() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try selectServerSession(f)
        let model = newDraft(f, remote: Self.folder("/srv", on: Self.rimu), opensOn: .remote)
        try copy(f, model, remote: Self.folder("/srv", on: Self.rimu), opensOn: .remote)
        #expect(folders(model) == [".", "."])
        #expect(model.validate().warnings == [
            .remoteServer: "This Session's terminals are on gordon, not on the server chosen here, so Server is unchanged.",
            .tabDirectory(slot: 0, tab: 0): CaptureTextTests.tabMeasured, .tabDirectory(slot: 0, tab: 1): CaptureTextTests.tabMeasured,
        ])
        model.setRemoteServer(pin: "aa11")
        #expect(model.validate().warnings[.remoteServer] == nil)
    }

    @Test func aMixedSessionInADraftWithAServer() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try select(f, tabs: [localTab(f.base.path + "/typed/web"), remoteTab("/srv/app/api")])
        let model = newDraft(f, remote: Self.folder("/srv"), opensOn: .remote)
        try copy(f, model, remote: Self.folder("/srv"), opensOn: .remote)
        #expect(folders(model) == ["web", "app/api"])
        #expect(model.validate().warnings == [.opensOn: "1 Tab from this Mac will open on gordon."])
    }

    @Test func aLocalSessionChangesNoRow() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try select(f, tabs: [localTab(f.base.path + "/typed/web"), localTab(f.base.path + "/typed/api")])
        for remote in [nil, Self.folder("/srv")] {
            let model = newDraft(f, remote: remote)
            try copy(f, model, remote: remote, opensOn: .thisMac)
            #expect(folders(model) == ["web", "api"])
            #expect(model.validate().warnings.isEmpty)
        }
    }

    @Test func anEmptyRemoteFolderIsFilledIn() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try selectServerSession(f)
        let empty = newDraft(f, remote: Self.folder(""), opensOn: .thisMac)
        try copy(f, empty, remote: Self.folder("/srv/app"), opensOn: .thisMac)
        #expect(folders(empty) == ["web", "api"])
        let typed = newDraft(f, remote: Self.folder("/opt/x"), opensOn: .remote)
        try copy(f, typed, remote: Self.folder("/opt/x"), opensOn: .remote)
        #expect(folders(typed) == [".", "."])
    }

    // MARK: - The question, and after Save

    @Test func cancellingTheQuestionChangesNoRow() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try selectServerSession(f)
        let model = newDraft(f)
        model.setTabCommand(0, "make")
        let before = model.draft
        #expect(model.copyFromCurrentSession() == .needsConfirmation)
        #expect(model.draft == before)
    }

    @Test func savedAndOpenedItsTabsAreInTheirFolders() throws {
        let f = try fixture()
        defer { f.tearDown() }
        let session = try selectServerSession(f)
        let model = newDraft(f)
        try copy(f, model, remote: Self.folder("/srv/app"), opensOn: .remote)
        let saved = try #require(model.save())
        #expect(session.projectID == nil)
        _ = try f.store.openProject(id: saved.id, mode: .openNew)
        #expect(f.slotRequests.map(\.workingDirectory) == ["/srv/app/web", "/srv/app/api"])
        #expect(f.requests.allSatisfy { $0.0 == Self.gordon })
    }
}
