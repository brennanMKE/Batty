// CopyRemoteSessionTests.swift

@testable import BattyHostTestSupport
import BattyXPCCore
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// "Copy from current Session" for a Session with terminals on a Paired
/// Server (#1056), through the Project Editor's own closure.
@MainActor
struct CopyRemoteSessionTests {
    private static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    private static let rimu = RemoteServerRef(pin: "bb22", name: "rimu")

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
            featureFlags: f.store.featureFlags)
        ProjectEditorWindowController.connectSaves(of: model, to: f.store)
        return model
    }

    /// A new draft with nothing at its default but the layout.
    private func newDraft(_ f: RemoteProjectFixture, root: String? = nil, names: NameCalls = NameCalls()) -> ProjectEditorViewModel {
        let model = model(f, names: names)
        model.requestNewProject()
        model.setRootPath(root ?? f.base.path + "/typed")
        model.setName("Mine")
        model.setColor(.pink)
        model.setSymbol(.hammer)
        model.setShared(true)
        names.roots = []
        return model
    }

    /// Copies, and checks that only the layout and `root` changed in the draft,
    /// and nothing in the store.
    private func copy(_ f: RemoteProjectFixture, _ model: ProjectEditorViewModel, root: String? = nil, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let stored = f.store.projectStore.projects
        var expected = try #require(model.draft?.makeProject(), sourceLocation: sourceLocation)
        #expect(model.copyFromCurrentSession(confirmDiscard: true) == .applied, sourceLocation: sourceLocation)
        let draft = try #require(model.draft, sourceLocation: sourceLocation)
        expected.layout = draft.makeProject().layout
        if let root { expected.rootPath = root }
        #expect(draft.makeProject() == expected, sourceLocation: sourceLocation)
        #expect(draft.sessionSource == nil, sourceLocation: sourceLocation)
        #expect(f.store.projectStore.projects == stored, sourceLocation: sourceLocation)
    }

    private func folders(_ model: ProjectEditorViewModel) -> [String] {
        model.panes.flatMap(\.tabs).map(\.workingDirectory)
    }

    // MARK: - The draft's folder

    @Test func aDraftWithAFolderKeepsIt() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try selectServerSession(f)
        let model = newDraft(f, root: "/srv/app")
        try copy(f, model)
        #expect(model.panes == [
            ProjectPane(kind: .terminal, tabs: [ProjectTab(title: "build", workingDirectory: "web"), ProjectTab(workingDirectory: "api")], activeTab: 0),
            ProjectPane(kind: .gitStatus, repositoryPath: "repo"), ProjectPane(kind: .systemMetrics),
        ])
        #expect(model.draft?.captureNotes.isEmpty == true && model.validate().errors.isEmpty)
    }

    @Test func aDraftWithoutAFolderTakesTheSessions() throws {
        let f = try fixture()
        defer { f.tearDown() }
        for (there, here) in [("/Users/ann/dev/app", NSHomeDirectory() + "/dev/app"), ("/srv/app", "/srv/app")] {
            try select(f, tabs: [remoteTab(there + "/web"), remoteTab(there + "/api")])
            let model = newDraft(f, root: "")
            try copy(f, model, root: here)
            #expect(folders(model) == ["web", "api"])
            #expect(model.draft?.rootNeedsChoosing == false)
        }
    }

    /// `/srv/app/web` isn't in the draft's folder on the server.
    @Test func aFolderOutsideTheDraftsIsResetAndSaysSo() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try selectServerSession(f)
        let model = newDraft(f, root: "/opt/x")
        try copy(f, model)
        #expect(folders(model) == [".", "."])
        #expect(model.draft?.captureNotes == [
            .tabDirectory(slot: 0, tab: 0): CaptureTextTests.tab, .tabDirectory(slot: 0, tab: 1): CaptureTextTests.tab, .repository(slot: 1): CaptureTextFixtures.view,
        ])
    }

    /// The Session's server is known and its folder is not.
    @Test func anUnknownFolderIsAskedFor() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try select(f, tabs: [remoteTab(nil)])
        let model = newDraft(f, root: "typed")
        #expect(model.copyFromCurrentSession(confirmDiscard: true) == .applied)
        #expect(model.draft?.rootNeedsChoosing == true)
        #expect(model.save() == nil)
        model.setRootPath("/srv/app")
        #expect(model.save()?.rootPath == "/srv/app")
    }

    // MARK: - Several computers

    /// `typed/web` is also a folder on this Mac.
    @Test func aTabOnAServerIsNotMeasuredFromAFolderHere() throws {
        let f = try fixture()
        defer { f.tearDown() }
        let typed = f.base.path + "/typed"
        try select(f, tabs: [localTab(typed + "/api"), remoteTab(typed + "/web", title: "there"), remoteTab("/opt/x")])
        let model = newDraft(f)
        try copy(f, model)
        #expect(folders(model).first == "api" && folders(model).last == ".")
        #expect(model.draft?.captureNotes[.tabDirectory(slot: 0, tab: 2)] == CaptureTextTests.tab)
    }

    @Test func aLocalSessionIsMeasuredHere() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try select(f, tabs: [localTab(f.base.path + "/typed/web"), localTab(f.base.path + "/typed/api")])
        let model = newDraft(f)
        try copy(f, model)
        #expect(folders(model) == ["web", "api"])
        #expect(model.draft?.captureNotes.isEmpty == true)
    }

    @Test func aStoredProjectIsOnlyEdited() throws {
        let f = try fixture()
        defer { f.tearDown() }
        var project = f.project
        project.rootPath = "/srv/app"
        project.color = .pink
        project.isShared = true
        try f.store.projectStore.upsert(project)
        let stored = try #require(f.store.projectStore.project(id: project.id))
        let model = model(f)
        model.requestSelect(stored.id)
        try selectServerSession(f)
        try copy(f, model)
        #expect(folders(model) == ["web", "api"])
        model.revert()
        #expect(model.draft == ProjectDraft(stored: stored))
        #expect(f.store.projectStore.project(id: stored.id) == stored)
    }

    // MARK: - The question, and after Save

    @Test func cancellingTheQuestionChangesNothing() throws {
        let f = try fixture()
        defer { f.tearDown() }
        try selectServerSession(f)
        let model = newDraft(f)
        model.setTabCommand(0, "make")
        let before = model.draft
        #expect(model.copyFromCurrentSession() == .needsConfirmation)
        #expect(model.draft == before)
    }

    @Test func savedAndOpenedOnTheServerItsTabsAreInTheirFolders() throws {
        let f = try fixture()
        defer { f.tearDown() }
        let session = try selectServerSession(f)
        let model = newDraft(f, root: "")
        try copy(f, model, root: "/srv/app")
        let saved = try #require(model.save())
        #expect(session.projectID == nil)
        let remote = ProjectServerChoice.remote(for: saved, on: Self.gordon)
        _ = try f.store.openProject(id: saved.id, mode: .openNew, onServer: remote)
        #expect(f.slotRequests.map(\.workingDirectory) == ["/srv/app/web", "/srv/app/api"])
        #expect(f.requests.allSatisfy { $0.0 == Self.gordon })
    }
}
