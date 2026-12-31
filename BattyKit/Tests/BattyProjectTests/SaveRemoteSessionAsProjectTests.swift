// SaveRemoteSessionAsProjectTests.swift

@testable import BattyHostTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Save Session as Project for a Session with terminals on a Paired Server
/// (#1038): what the new draft takes from it, and what Save does to it.
@MainActor
struct SaveRemoteSessionAsProjectTests {
    private static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    private static let rimu = RemoteServerRef(pin: "bb22", name: "rimu")
    private static let renamedGordon = GatewayPairedServer(pin: "aa11", name: "Renamed", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "renamed")

    // MARK: - Fixtures

    /// A remote Tab whose terminal reported `reported`, whose server says it
    /// is in `belfry`, and which was created in `created`.
    private func remoteTab(
        _ reported: String? = nil, belfry: String? = nil, created: String? = nil, home: String? = nil,
        on server: RemoteServerRef = gordon, title: String? = nil
    ) -> TabRuntime {
        let request = RemoteTerminalRequest.create(workingDirectory: created, command: nil, labels: [:], tags: [])
        let tab = TabRuntime(titleOverride: title, remote: RemoteTabSpec(server: server, request: request, channel: FakeRemoteChannel(), clock: TestClock()))
        if belfry != nil || home != nil {
            tab.remote?.apply(RemoteTerminalSnapshot(
                terminalID: UUID().uuidString, connection: .connecting,
                metadata: belfry.map { TerminalMetadata(workingDirectory: $0) }, home: home))
        }
        if let reported { tab.applyReportedWorkingDirectory(reported) }
        return tab
    }

    private func localTab(_ folder: String?, title: String? = nil) -> TabRuntime {
        TabRuntime(titleOverride: title, workingDirectory: folder, hostBridgeFactory: .disabled)
    }

    /// The fixture's plain Session, given `panes` side by side and a title
    /// and color that aren't the defaults.
    @discardableResult
    private func session(_ f: RemoteProjectFixture, _ panes: [PaneRuntime]) throws -> SessionRuntime {
        let session = try #require(f.store.windows.first?.sessions.first)
        let nodes = panes.map(SplitTreeNode.leaf)
        session.tree.root = nodes.dropFirst().reduce(nodes[0]) {
            .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: $0, right: $1)
        }
        session.tree.focusedPaneID = panes[0].id
        session.title = "Website"
        session.colorIndex = SessionColor.pink.rawValue
        return session
    }

    @discardableResult
    private func session(_ f: RemoteProjectFixture, tabs: [TabRuntime]) throws -> SessionRuntime {
        try session(f, [PaneRuntime(tabs: tabs)])
    }

    private func newDraft(_ f: RemoteProjectFixture, _ session: SessionRuntime) -> ProjectDraft {
        SaveSessionAsProject.draft(for: session, destination: .newProject, store: f.store, nameForRoot: { _ in nil })
    }

    /// A folder of the server's home, as the Project has it.
    private func here(_ folder: String) -> String { NSHomeDirectory() + folder.dropFirst() }

    private func folders(_ draft: ProjectDraft) -> [String] {
        draft.layout.panes.flatMap(\.tabs).map(\.workingDirectory)
    }

    private func plain() throws -> RemoteProjectFixture { try RemoteProjectFixture(plainSession: true, remoteViews: true) }

    // MARK: - Draft

    @Test func theFolderOnTheServerIsTheProjectsFolder() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app", title: "build")])
        let draft = newDraft(f, session)
        #expect(draft.rootPath == "/srv/app" && !draft.rootNeedsChoosing)
        #expect(draft.hosts == ["aa11": ProjectHostUse()])
        #expect(draft.name == "Website")
        #expect(draft.color == .pink)
        #expect(draft.layout.panes.flatMap(\.tabs) == [ProjectTab(title: "build", workingDirectory: ".")])
        #expect(draft.captureNotes.isEmpty && !draft.makeProject().opensRemotely)
    }

    @Test func tabFoldersAreRelativeToTheCommonParent() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, [
            PaneRuntime(tabs: [remoteTab("/srv/app/web/src"), remoteTab("/srv/app/web")]),
            PaneRuntime(tabs: [remoteTab("/srv/app/api")]),
        ])
        let draft = newDraft(f, session)
        #expect(draft.rootPath == "/srv/app")
        #expect(folders(draft) == ["web/src", "web", "api"])
        #expect(draft.captureNotes.isEmpty)
    }

    @Test func serverViewsAreKept() throws {
        let f = try plain()
        defer { f.tearDown() }
        func view(_ kind: PaneContentKind, on server: RemoteServerRef, _ content: any PaneContentLifecycle) -> PaneRuntime {
            PaneRuntime(kind: kind, source: .server(server), isSessionSelected: false, contentFactory: { _ in content })
        }
        let session = try session(f, [
            PaneRuntime(tabs: [remoteTab("/srv/app")]),
            view(.gitStatus, on: Self.gordon, GitStatusPaneContent(directoryPath: "/srv/app/repo", server: Self.gordon, data: f.data)),
            view(.systemMetrics, on: Self.gordon, SystemMetricsPaneContent(server: Self.gordon, data: f.data)),
            view(.systemMetrics, on: Self.rimu, SystemMetricsPaneContent(server: Self.rimu, data: f.data)),
        ])
        let draft = newDraft(f, session)
        #expect(draft.layout.panes.dropFirst().map { $0 } == [ProjectPane(kind: .gitStatus, repositoryPath: "repo"), ProjectPane(kind: .systemMetrics)])
    }

    @Test func savedProjectReopensOnTheServerInTheSameFolders() throws {
        let f = try plain()
        defer { f.tearDown() }
        let original = ["/srv/app/web/src", "/srv/app/web", "/srv/app/api"]
        let session = try session(f, [
            PaneRuntime(tabs: [remoteTab(original[0], title: "build"), remoteTab(original[1])]),
            PaneRuntime(tabs: [remoteTab(original[2])]),
        ])
        let saved = newDraft(f, session).makeProject()
        try f.store.projectStore.upsert(saved)
        _ = try f.store.openProject(id: saved.id, mode: .openNew, onServer: ProjectServerChoice.remote(for: saved, on: Self.gordon))
        #expect(f.slotRequests.map(\.workingDirectory) == original)
        #expect(f.requests.allSatisfy { $0.0 == Self.gordon })
    }

    /// Against a literal, so it says what a local Session's draft is, not
    /// only that two calls agree.
    @Test func localSessionDraftIsUnchanged() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, [
            PaneRuntime(tabs: [localTab(f.base.path, title: "build"), localTab(f.base.path + "/src")]),
            PaneRuntime(tabs: [localTab(f.base.path + "/docs")]),
        ])
        session.tree.root.firstLeafPane.tabs[0].projectStartupCommand = "make"
        var draft = newDraft(f, session)
        let id = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000001038"))
        draft.id = id
        let expected = Project(
            id: id, name: "Website", rootPath: f.base.path, color: .pink,
            layout: ProjectLayout(
                root: .split(direction: .horizontal, children: [
                    .pane(ProjectPane(kind: .terminal, tabs: [
                        ProjectTab(title: "build", workingDirectory: ".", startupCommand: "make"), ProjectTab(workingDirectory: "src"),
                    ], activeTab: 0)),
                    .pane(ProjectPane(kind: .terminal, tabs: [ProjectTab(workingDirectory: "docs")], activeTab: 0)),
                ]),
                preset: .horizontalSplit, focusedSlot: 0, splitFractions: [[0.5, 0.5]]),
            runStartupCommandsOnOpen: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        #expect(String(decoding: try encoder.encode(draft.makeProject()), as: UTF8.self) == String(decoding: try encoder.encode(expected), as: UTF8.self))
        #expect(draft.captureNotes.isEmpty)
        #expect(!draft.rootNeedsChoosing)
    }

    @Test func aMixedSessionTakesTheFolderOfItsTabsHere() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app"), localTab(f.base.path + "/src")])
        let draft = newDraft(f, session)
        #expect(draft.rootPath == f.base.path + "/src" && !draft.rootNeedsChoosing)
        #expect(draft.hosts.isEmpty)
        #expect(draft.captureNotes == [.tabDirectory(slot: 0, tab: 0): CaptureTextTests.tab])
    }

    @Test func aSessionOnTwoServersTakesTheFolderOfTheTabInFront() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app"), remoteTab("/srv/other", on: Self.rimu)])
        let draft = newDraft(f, session)
        #expect(draft.rootPath == "/srv/app" && !draft.rootNeedsChoosing && draft.hosts.isEmpty)
        #expect(draft.captureNotes == [.tabDirectory(slot: 0, tab: 1): CaptureTextTests.tab])
        let pane = session.tree.root.firstLeafPane
        pane.activeTabID = pane.tabs[1].id
        #expect(newDraft(f, session).rootPath == "/srv/other")
    }

    /// The server's folder also exists on this Mac, so nothing else rules it out.
    @Test func aServerFolderIsNeverTheLocalRoot() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab(f.base.path)])
        let captured = SessionProjectCapture.capture(session: session, homeDirectory: "/Users/me")
        #expect(captured.rootPath == "/Users/me")
        #expect(captured.rootIsFallback)
    }

    @Test func gateOffOrUnpairedServerAsksForTheFolder() throws {
        let off = try RemoteProjectFixture(optIn: false, plainSession: true)
        defer { off.tearDown() }
        let unpaired = try RemoteProjectFixture(plainSession: true, servers: [RemoteProjectOpenTests.rimu])
        defer { unpaired.tearDown() }
        for f in [off, unpaired] {
            let draft = newDraft(f, try session(f, tabs: [remoteTab("/srv/app")]))
            #expect(draft.rootNeedsChoosing && draft.hosts.isEmpty)
        }
    }

    @Test func unloadedServerListTrustsTheTab() throws {
        let f = try RemoteProjectFixture(plainSession: true, servers: nil)
        defer { f.tearDown() }
        let draft = newDraft(f, try session(f, tabs: [remoteTab("/srv/app")]))
        #expect(draft.rootPath == "/srv/app" && draft.hosts == ["aa11": ProjectHostUse()])
    }

    // MARK: - The folder on the server

    @Test func belfryFolderIsUsedWhenTheShellReportsNone() throws {
        let f = try plain()
        defer { f.tearDown() }
        let draft = newDraft(f, try session(f, tabs: [remoteTab(belfry: "/srv/belfry", created: "/srv/created")]))
        #expect(draft.rootPath == "/srv/belfry")
    }

    @Test func createdFolderIsUsedWhenNothingIsReported() throws {
        let f = try plain()
        defer { f.tearDown() }
        let draft = newDraft(f, try session(f, tabs: [remoteTab(created: "~/created")]))
        #expect(draft.rootPath == here("~/created"))
        #expect(draft.captureNotes.isEmpty)
    }

    @Test func reportedFolderWinsOverBelfryAndCreatedFolders() throws {
        let f = try plain()
        defer { f.tearDown() }
        let draft = newDraft(f, try session(f, tabs: [remoteTab("/srv/shell", belfry: "/srv/belfry", created: "/srv/created")]))
        #expect(draft.rootPath == "/srv/shell")
    }

    @Test func tildeAndAbsoluteFoldersShareAParent() throws {
        let f = try plain()
        defer { f.tearDown() }
        let byPath = newDraft(f, try session(f, tabs: [remoteTab(created: "~/dev/app/api"), remoteTab("/Users/ann/dev/app/web")]))
        #expect(byPath.rootPath == here("~/dev/app"))
        #expect(folders(byPath) == ["api", "web"])
        #expect(byPath.captureNotes.isEmpty)

        let byHome = newDraft(f, try session(f, tabs: [remoteTab(created: "~/app"), remoteTab(belfry: "/root/web", home: "/root")]))
        #expect(byHome.rootPath == NSHomeDirectory())
        #expect(folders(byHome) == ["app", "web"])

        let tildeOnly = newDraft(f, try session(f, tabs: [remoteTab(created: "~/dev/a"), remoteTab(created: "~/dev/b")]))
        #expect(tildeOnly.rootPath == here("~/dev"))
        #expect(folders(tildeOnly) == ["a", "b"])

        let unknownHome = newDraft(f, try session(f, tabs: [remoteTab(created: "~/dev/a"), remoteTab("/srv/b")]))
        #expect(unknownHome.rootPath == here("~/dev/a"))
        #expect(folders(unknownHome) == [".", "."])
        #expect(Array(unknownHome.captureNotes.keys) == [.tabDirectory(slot: 0, tab: 1)])
    }

    @Test func similarNamesAreNotAParent() {
        #expect(SessionTerminalHome.commonFolder(of: ["/srv/app", "/srv/app2"], home: nil) == "/srv")
        #expect(SessionTerminalHome.commonFolder(of: ["/srv/app", "/opt/app"], home: nil) == "/srv/app")
        #expect(SessionTerminalHome.commonFolder(of: ["~/a", "~/b"], home: nil) == "~")
        #expect(SessionTerminalHome.commonFolder(of: [], home: "/Users/ann") == nil)
    }

    /// `/` only when every terminal is there.
    @Test func foldersThatShareOnlyTheRootGiveOneOfThem() {
        typealias Home = SessionTerminalHome
        #expect(Home.commonFolder(of: ["/srv/app", "/opt/app"], home: nil, preferring: "/opt/app") == "/opt/app")
        #expect(Home.commonFolder(of: ["/", "/opt/app"], home: nil, preferring: "/") == "/opt/app")
        #expect(Home.commonFolder(of: ["/", "~/app"], home: nil) == "~/app")
        #expect(Home.commonFolder(of: ["/", "/"], home: nil, preferring: "/") == "/")
        #expect(Home.commonFolder(of: ["~/app", "/opt/app"], home: "/Users/ann", preferring: "~/app") == "/Users/ann/app")
        #expect(Home.commonFolder(of: ["/srv/app/a", "/srv/app/b"], home: nil, preferring: "/srv/app/b") == "/srv/app")
    }

    /// The user's own save, with the Tab in front.
    @Test func theDraftTakesTheFolderOfTheTabInFront() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/Users/ann/dev/app"), remoteTab("/Volumes/External/dev/app")])
        let pane = session.tree.root.firstLeafPane
        pane.activeTabID = pane.tabs[1].id
        let draft = newDraft(f, session)
        #expect(draft.rootPath == "/Volumes/External/dev/app")
        #expect(folders(draft) == [".", "."])
        #expect(Array(draft.captureNotes.keys) == [.tabDirectory(slot: 0, tab: 0)])
    }

    @Test func anUnknownServerFolderIsAskedFor() throws {
        let f = try plain()
        defer { f.tearDown() }
        let model = editor(f, newDraft(f, try session(f, tabs: [remoteTab(title: "one"), remoteTab()])))
        #expect(model.draft?.rootPath == "" && model.draft?.hosts == ["aa11": ProjectHostUse()])
        #expect(model.validate().errors == [.root: "Choose the Project's root folder."])
        #expect(model.save() == nil)
        model.setRootPath("/srv/app")
        #expect(model.save()?.rootPath == "/srv/app")
    }

    @Test func oneUnknownFolderKeepsTheOthersAndNotesIt() throws {
        let f = try plain()
        defer { f.tearDown() }
        let draft = newDraft(f, try session(f, tabs: [remoteTab("/srv/app/web"), remoteTab(), remoteTab("/srv/app/api")]))
        #expect(draft.rootPath == "/srv/app")
        #expect(folders(draft) == ["web", ".", "api"])
        #expect(Array(draft.captureNotes.keys) == [.tabDirectory(slot: 0, tab: 1)])
    }

    // MARK: - The same folder on this Mac

    @Test func localRootSwapsTheServersHomeForThisMacs() throws {
        let f = try plain()
        defer { f.tearDown() }
        func localRoot(_ tab: TabRuntime) throws -> String? {
            let tree = try session(f, tabs: [tab]).tree
            guard case .server(_, let root) = SessionTerminalHome.of(tree, pairedServers: [Self.gordon], gateOpen: true, localHome: "/Users/me") else { return nil }
            return root
        }
        #expect(try localRoot(remoteTab("/Users/ann/dev/app")) == "/Users/me/dev/app")
        #expect(try localRoot(remoteTab("/home/ann")) == "/Users/me")
        #expect(try localRoot(remoteTab(created: "~/dev/app")) == "/Users/me/dev/app")
        #expect(try localRoot(remoteTab(belfry: "/root/app", home: "/root")) == "/Users/me/app")
        #expect(try localRoot(remoteTab("/srv/app")) == "/srv/app")
        #expect(try localRoot(remoteTab("/Users/Shared/app")) == "/Users/Shared/app")
        #expect(try localRoot(remoteTab()) == "/Users/me")
    }

    @Test func theFolderNeedNotBeHere() throws {
        let f = try plain()
        defer { f.tearDown() }
        let missing = f.base.path + "/not-here"
        let model = editor(f, newDraft(f, try session(f, tabs: [remoteTab(missing + "/web"), remoteTab(missing + "/api")])))
        #expect(model.draft?.rootPath == missing)
        #expect(model.validate().errors.isEmpty)
        let saved = try #require(model.save())
        #expect(saved.rootPath == missing && folders(saved) == ["web", "api"])
        #expect(!FileManager.default.fileExists(atPath: missing))
    }

    // MARK: - Update Project

    @Test func updateKeepsTheFolder() throws {
        let f = try plain()
        defer { f.tearDown() }
        var project = f.project
        project.rootPath = "/srv"
        try f.store.projectStore.upsert(project)
        let session = try session(f, tabs: [remoteTab("/srv/app/web"), remoteTab(created: "/srv/app/api"), remoteTab("/srv/app", on: Self.rimu), localTab(f.base.path)])
        session.linkProject(id: project.id, symbol: nil, symbolName: nil)
        session.remoteOverride = Self.srv
        let draft = SaveSessionAsProject.draft(for: session, destination: .update(project.id), store: f.store)
        #expect(draft.rootPath == "/srv")
        #expect(folders(draft) == ["app/web", "app/api", ".", "."], "the created-in folder is kept too")
        #expect(draft.captureNotes == [.tabDirectory(slot: 0, tab: 2): CaptureTextTests.tab, .tabDirectory(slot: 0, tab: 3): CaptureTextTests.tab])
    }

    // MARK: - After Save

    @Test func savingLinksTheSessionToItsServer() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app")])
        let saved = try #require(editor(f, newDraft(f, session)).save())
        #expect(session.projectID == saved.id)
        #expect(session.remoteHome == SessionRemoteHome(server: Self.gordon, folder: "/srv/app", localRoot: nil))
        let tab = try #require(f.store.newTabFollowingHome(in: try f.window(of: session)))
        #expect(tab.isRemote)
        #expect(f.requests.last?.0 == Self.gordon)
        #expect(f.lastCreate?.labels == ["batty.project": saved.id.uuidString.lowercased()])
        // Only a followed list reaches the home.
        f.directory.replace(with: [])
        f.directory.replace(with: [Self.renamedGordon])
        #expect(session.remoteHome?.server.name == "renamed")
    }

    @Test func saveAsNewFromARemoteSessionTakesTheNewFolder() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app/web"), remoteTab("/srv/app/api")])
        session.linkProject(id: f.project.id, symbol: nil, symbolName: nil)
        session.remoteOverride = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv")
        let saved = try #require(editor(f, newDraft(f, session)).save())
        #expect(session.remoteOverride == Self.gordonApp)
        #expect(session.remoteHome?.folder == "/srv/app")
        let update = SaveSessionAsProject.draft(for: session, destination: .update(saved.id), store: f.store)
        #expect(folders(update) == ["web", "api"] && update.rootPath == "/srv/app")
    }

    @Test func updatingARemoteSessionKeepsItsServer() throws {
        let f = try plain()
        defer { f.tearDown() }
        var project = f.project
        project.rootPath = f.base.path
        try f.store.projectStore.upsert(project)
        let session = try session(f, tabs: [remoteTab("/srv/one-off")])
        session.linkProject(id: project.id, symbol: nil, symbolName: nil)
        session.setProjectBase(project)
        let override = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/one-off")
        session.remoteOverride = override
        #expect(editor(f, SaveSessionAsProject.draft(for: session, destination: .update(f.project.id), store: f.store)).save() != nil)
        #expect(session.remoteOverride == override)
    }

    @Test func startupCommandsCarryWithoutAnApproval() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app", title: "build"), remoteTab("/srv/app")])
        session.tree.root.firstLeafPane.tabs[0].projectStartupCommand = "make"
        let saved = try #require(editor(f, newDraft(f, session)).save())
        #expect(saved.layout.panes.flatMap(\.tabs).map(\.startupCommand) == ["make", nil])
        #expect(saved.approvedCommandsHash == nil && saved.hosts == ["aa11": ProjectHostUse()])
        #expect(ProjectStartupTrust.decide(saved) == .prompt)
        #expect(ProjectStartupTrust.decide(saved.opening(on: ProjectServerChoice.remote(for: saved, on: Self.gordon))) == .prompt)
    }

    // MARK: - batty project create --from-session

    @Test func createFromSessionSavesTheFolder() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app/web"), remoteTab("/srv/app/api")])
        let outcome = await f.store.createProjectForXPC(ProjectWriteRequest(name: "Made", layout: .fromSession(session.id)))
        guard case .success(let reply) = outcome else { Issue.record("\(outcome)"); return }
        #expect(reply.rootPath == "/srv/app" && reply.remote == nil && reply.opensOn == nil)
        #expect(reply.warnings == [Self.notHere])
        let saved = try #require(f.store.projectStore.project(named: "Made"))
        #expect(saved.rootPath == "/srv/app" && saved.hosts == ["aa11": ProjectHostUse()] && !saved.opensRemotely)
        #expect(folders(saved) == ["web", "api"])
        #expect(session.remoteHome?.server == Self.gordon)
    }

    private static let notHere = "path: This folder isn't on this Mac."
    private static let placeIsNotStored = "a Project doesn't store where it opens; use `batty project open NAME --server HOST`"

    /// `--remote`, `--opens-on` and `--no-remote` of an older script.
    @Test func whereItOpensIsNotSavedAndTheReplySaysSo() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [localTab(f.base.path)])
        let requests = [
            ProjectWriteRequest(name: "A", layout: .fromSession(session.id), remoteServer: "nobody"),
            ProjectWriteRequest(name: "B", layout: .fromSession(session.id), clearRemote: true),
            ProjectWriteRequest(name: "C", layout: .fromSession(session.id), opensOn: "remote"),
        ]
        for request in requests {
            guard case .success(let reply) = await f.store.createProjectForXPC(request) else { Issue.record("not saved"); continue }
            #expect(reply.warnings == [Self.placeIsNotStored] && reply.opensOn == "this-mac" && reply.remote == nil)
            let saved = try #require(f.store.projectStore.project(id: reply.id))
            #expect(saved.rootPath == f.base.path && saved.hosts.isEmpty && !saved.opensRemotely)
        }
    }

    // MARK: - batty project edit --from-session, from another Project's Session

    /// Two Tabs and a Git Status Pane on gordon, in a Session that isn't
    /// `f.project`'s.
    private func serverSession(_ f: RemoteProjectFixture) throws -> SessionRuntime {
        let git = PaneRuntime(kind: .gitStatus, source: .server(Self.gordon), isSessionSelected: false, contentFactory: { _ in
            GitStatusPaneContent(directoryPath: "/srv/app/repo", server: Self.gordon, data: f.data)
        })
        return try session(f, [PaneRuntime(tabs: [remoteTab("/srv/app/web", title: "build"), remoteTab("/srv/app/api")]), git])
    }

    private func savedFolders(_ f: RemoteProjectFixture, _ name: String) throws -> [String] {
        try #require(f.store.projectStore.project(named: name)).layout.panes.flatMap(\.tabs).map(\.workingDirectory)
    }

    /// Stores `f.project` with the folder `root`, edits it from `session` and
    /// returns what was saved.
    private func edited(
        _ f: RemoteProjectFixture, from session: SessionRuntime, root: String? = nil, _ request: (inout ProjectWriteRequest) -> Void = { _ in }
    ) async throws -> Project {
        var project = f.project
        project.rootPath = root ?? f.base.path
        try f.store.projectStore.upsert(project)
        #expect(session.projectID != project.id)
        var edit = ProjectWriteRequest(target: project.name, layout: .fromSession(session.id))
        request(&edit)
        let outcome = await f.store.editProjectForXPC(edit)
        guard case .success = outcome else { throw EditFailed(outcome: "\(outcome)") }
        return try #require(f.store.projectStore.project(id: project.id))
    }

    private struct EditFailed: Error { let outcome: String }

    private static let srv = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv")

    @Test func editFromAnotherSessionMeasuresFromTheProjectsFolder() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try serverSession(f)
        session.tree.root.firstLeafPane.tabs[1].projectStartupCommand = "make"
        let saved = try await edited(f, from: session, root: "/srv")
        #expect(saved.layout.panes.map(\.kind) == [.terminal, .gitStatus])
        #expect(saved.layout.panes[0].tabs == [ProjectTab(title: "build", workingDirectory: "app/web"), ProjectTab(workingDirectory: "app/api", startupCommand: "make")])
        #expect(saved.layout.panes[1].repositoryPath == "app/repo")
        #expect(saved.rootPath == "/srv" && saved.name == "Batty")
    }

    @Test func editFromALocalSessionMeasuresFromTheStoredRoot() async throws {
        let f = try plain()
        defer { f.tearDown() }
        for folder in ["web", "api"] {
            try FileManager.default.createDirectory(at: f.base.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let session = try session(f, tabs: [localTab(f.base.path + "/web"), localTab(f.base.path + "/api")])
        session.tree.root.firstLeafPane.tabs[0].projectStartupCommand = "make"
        let saved = try await edited(f, from: session)
        #expect(saved.layout.panes.flatMap(\.tabs) == [ProjectTab(workingDirectory: "web", startupCommand: "make"), ProjectTab(workingDirectory: "api")])
        #expect(saved.rootPath == f.base.path)
    }

    /// The path of the same edit is what the layout is measured from.
    @Test func editAppliesThePathBeforeTheLayoutIsMeasured() async throws {
        let h = try plain()
        defer { h.tearDown() }
        let local = try session(h, tabs: [localTab(h.base.path + "/web")])
        let moved = try await edited(h, from: local, root: NSHomeDirectory()) { $0.rootPath = h.base.path }
        #expect(folders(moved) == ["web"])
    }

    // MARK: - What batty project edit --from-session says and measures from

    private static let resetTab = CaptureTextTests.tab

    private func view(_ kind: PaneContentKind, on server: RemoteServerRef? = nil, _ content: any PaneContentLifecycle) -> PaneRuntime {
        PaneRuntime(kind: kind, source: server.map(PaneSource.server) ?? .thisMac, isSessionSelected: false, contentFactory: { _ in content })
    }

    private func makeFolders(_ f: RemoteProjectFixture, _ names: String...) throws {
        for name in names {
            try FileManager.default.createDirectory(at: f.base.appendingPathComponent(name), withIntermediateDirectories: true)
        }
    }

    /// Stores `f.project` with the folder `root`, makes `session` one of its
    /// own when `own`, edits the Project from it and returns what was saved and said.
    private func editReply(
        _ f: RemoteProjectFixture, from session: SessionRuntime, own: Bool = false, override: ProjectRemote? = nil, root: String? = nil,
        background: TerminalBackgroundSettings? = nil, _ request: (inout ProjectWriteRequest) -> Void = { _ in }
    ) async throws -> (saved: Project, warnings: [String]) {
        var project = f.project
        project.rootPath = root ?? f.base.path
        project.background = background
        try f.store.projectStore.upsert(project)
        if own {
            session.linkProject(id: project.id, symbol: nil, symbolName: nil)
            session.setProjectBase(project)
            session.remoteOverride = override
        }
        return try await editAgain(f, from: session, request)
    }

    private func editAgain(
        _ f: RemoteProjectFixture, from session: SessionRuntime, _ request: (inout ProjectWriteRequest) -> Void = { _ in }
    ) async throws -> (saved: Project, warnings: [String]) {
        var edit = ProjectWriteRequest(target: f.project.name, layout: .fromSession(session.id))
        request(&edit)
        let outcome = await f.store.editProjectForXPC(edit)
        guard case .success(let reply) = outcome else { throw EditFailed(outcome: "\(outcome)") }
        return (try #require(f.store.projectStore.project(id: f.project.id)), reply.warnings)
    }

    private func folders(_ project: Project) -> [String] {
        project.layout.panes.flatMap(\.tabs).map(\.workingDirectory)
    }

    private func repositories(_ project: Project) -> [String?] {
        project.layout.panes.filter { $0.kind == .gitStatus }.map(\.repositoryPath)
    }

    @Test func editNamesTheLocalFoldersItResets() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "web")
        let session = try session(f, [
            PaneRuntime(tabs: [localTab(f.base.path + "/web", title: "build"), localTab("/opt/elsewhere", title: "logs")]),
            view(.gitStatus, GitStatusPaneContent(directoryPath: "/opt/elsewhere/repo")),
        ])
        session.tree.root.firstLeafPane.tabs[1].projectStartupCommand = "make"
        let (saved, warnings) = try await editReply(f, from: session)
        #expect(saved.layout.panes[0].tabs == [
            ProjectTab(title: "build", workingDirectory: "web"), ProjectTab(title: "logs", workingDirectory: ".", startupCommand: "make"),
        ])
        #expect(repositories(saved) == [nil])
        #expect(warnings == [
            "layout.panes[0].tabs[1].cwd: " + Self.resetTab,
            "layout.panes[1].repository: This view was showing a repository outside the root folder, so it is set to the root. Choose a folder inside the root to change it.",
        ])
    }

    @Test func editNamesTheServerFoldersItResets() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app", title: "build"), remoteTab("/opt/app"), remoteTab("/srv/api", on: Self.rimu)])
        let (saved, warnings) = try await editReply(f, from: session, own: true, override: Self.srv, root: "/srv")
        #expect(folders(saved) == ["app", ".", "."])
        #expect(warnings == [1, 2].map { "layout.panes[0].tabs[\($0)].cwd: " + Self.resetTab } + [Self.notHere])
    }

    /// Two Tabs in `f`'s folder, and views that read gordon and rimu.
    private func sessionWithServerViews(_ f: RemoteProjectFixture) throws -> SessionRuntime {
        try makeFolders(f, "web", "api")
        return try session(f, [
            view(.gitStatus, on: Self.gordon, GitStatusPaneContent(directoryPath: "/srv/app/repo", server: Self.gordon, data: f.data)),
            PaneRuntime(tabs: [localTab(f.base.path, title: "build"), localTab(f.base.path + "/api")]),
            view(.systemMetrics, on: Self.rimu, SystemMetricsPaneContent(server: Self.rimu, data: f.data)),
        ])
    }

    private static let leftOut = "layout: left out 2 Panes that read a server this Session wasn't opened on: Git Status (gordon), System Metrics (rimu)"

    @Test func editNamesTheViewsItLeavesOut() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let (saved, warnings) = try await editReply(f, from: sessionWithServerViews(f))
        #expect(saved.layout.panes.map(\.kind) == [.terminal])
        #expect(folders(saved) == [".", "api"])
        #expect(warnings == [Self.leftOut])
    }

    @Test func createNamesTheViewsItLeavesOut() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try sessionWithServerViews(f)
        let outcome = await f.store.createProjectForXPC(ProjectWriteRequest(name: "Made", layout: .fromSession(session.id)))
        guard case .success(let reply) = outcome else { Issue.record("\(outcome)"); return }
        #expect(reply.warnings == [Self.leftOut])
        #expect(try #require(f.store.projectStore.project(named: "Made")).layout.panes.map(\.kind) == [.terminal])
    }

    @Test func editFromTheProjectsOwnSessionMeasuresFromTheNewPath() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "site/web", "site/api", "site/repo")
        let site = f.base.path + "/site"
        let session = try session(f, [
            PaneRuntime(tabs: [localTab(site + "/web", title: "build"), localTab(site + "/api")]),
            view(.gitStatus, GitStatusPaneContent(directoryPath: site + "/repo")),
        ])
        let (saved, warnings) = try await editReply(f, from: session, own: true) { $0.rootPath = site }
        #expect(saved.rootPath == site)
        #expect(folders(saved) == ["web", "api"])
        #expect(repositories(saved) == ["repo"])
        #expect(warnings.isEmpty)
    }

    @Test func editFromTheProjectsOwnRemoteSessionMeasuresFromTheNewPath() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let (saved, warnings) = try await editReply(f, from: serverSession(f), own: true, override: Self.gordonApp, root: "/srv/app") { $0.rootPath = "/srv" }
        #expect(saved.rootPath == "/srv")
        #expect(folders(saved) == ["app/web", "app/api"])
        #expect(repositories(saved) == ["app/repo"])
        #expect(warnings == [Self.notHere])
    }

    /// As one that an older Batty opened in the server's own folder.
    @Test func editFromASessionInAnotherFolderThereMeasuresFromIt() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "web", "api", "repo")
        let session = try serverSession(f)
        let (saved, warnings) = try await editReply(f, from: session, own: true, override: Self.gordonApp)
        #expect(saved.rootPath == f.base.path)
        #expect(folders(saved) == ["web", "api"])
        #expect(repositories(saved) == ["repo"])
        #expect(session.remoteOverride == Self.gordonApp)
        #expect(warnings.isEmpty)
    }

    @Test func editThatFitsAddsNoWarning() async throws {
        for own in [false, true] {
            let f = try plain()
            defer { f.tearDown() }
            try makeFolders(f, "web", "repo")
            let local = try session(f, [
                PaneRuntime(tabs: [localTab(f.base.path + "/web", title: "build")]),
                view(.gitStatus, GitStatusPaneContent(directoryPath: f.base.path + "/repo")),
            ])
            let (here, quiet) = try await editReply(f, from: local, own: own)
            #expect(folders(here) == ["web"] && repositories(here) == ["repo"])
            #expect(quiet.isEmpty)

            let g = try plain()
            defer { g.tearDown() }
            let (there, silent) = try await editReply(g, from: serverSession(g), own: own, override: own ? Self.srv : nil, root: "/srv")
            #expect(folders(there) == ["app/web", "app/api"] && repositories(there) == ["app/repo"])
            #expect(silent == [Self.notHere])
        }
    }

    @Test func editDoesNotSayTheProjectLostItsBackground() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [localTab("/opt/elsewhere", title: "build")])
        session.setBackgroundOverride(TerminalBackgroundSettings(imagePath: f.base.path + "/missing.png"))
        let stored = TerminalBackgroundSettings(imagePath: nil).withTerminalOpacity(0.4)
        let (saved, warnings) = try await editReply(f, from: session, background: stored)
        #expect(saved.background == stored)
        #expect(warnings == ["layout.panes[0].tabs[0].cwd: " + Self.resetTab])
    }

    @Test func editWarningsNeverNameAFolder() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, [
            PaneRuntime(tabs: [localTab("/opt/secret-place"), remoteTab("/srv/secret-place")]),
            view(.gitStatus, GitStatusPaneContent(directoryPath: "/opt/secret-place")),
            view(.gitStatus, on: Self.rimu, GitStatusPaneContent(directoryPath: "/srv/secret-place", server: Self.rimu, data: f.data)),
        ])
        let (_, warnings) = try await editReply(f, from: session)
        #expect(warnings.count == 4)
        #expect(!warnings.contains { $0.contains("secret-place") || $0.contains("/srv") || $0.contains(f.base.path) })
    }

    private static let gordonApp = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app")
    private static let rimuApp = ProjectRemote(serverKeyHash: "bb22", serverName: "rimu", rootPath: "/srv/app")

    /// A Tab restored without its command finds it in a layout saved from a
    /// Session on another server than one of its views.
    @Test func commandsSettleInALayoutSavedFromARemoteSession() async throws {
        let f = try RemoteProjectFixture(plainSession: true, remoteViews: true, servers: [RemoteProjectFixture.gordon, RemoteProjectOpenTests.rimu])
        defer { f.tearDown() }
        let session = try session(f, [
            view(.gitStatus, on: Self.gordon, GitStatusPaneContent(directoryPath: "/srv/app/repo", server: Self.gordon, data: f.data)),
            PaneRuntime(tabs: [remoteTab("/srv/app/web", on: Self.rimu, title: "build"), remoteTab("/srv/app/api")]),
        ])
        let tabs = session.tree.allPanes.flatMap(\.tabs).filter(\.isRemote)
        tabs[1].projectStartupCommand = "make"
        let (saved, _) = try await editReply(f, from: session, own: true, override: Self.rimuApp, root: "/srv/app")
        #expect(saved.layout.panes.map(\.kind) == [.terminal])
        for tab in tabs {
            tab.projectStartupCommand = nil
            tab.startupCommandRecord = .notRecorded
        }
        f.store.settleRestoredStartupCommands(of: session, from: saved)
        #expect(tabs.map(\.projectStartupCommand) == [nil, "make"])
        #expect(tabs.allSatisfy { $0.startupCommandRecord == .sure })
    }

    /// A second Project, which no save here may change.
    private func decoy(_ f: RemoteProjectFixture) throws -> Project {
        let project = Project(
            name: "Decoy", rootPath: f.base.path, color: .pink,
            layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(title: "keep", workingDirectory: "web", startupCommand: "make keep")]))),
            runStartupCommandsOnOpen: true, hosts: ["aa11": ProjectHostUse()])
        try f.store.projectStore.upsert(project)
        return try #require(f.store.projectStore.project(id: project.id))
    }

    // MARK: - Where batty project create --from-session measures from

    /// Creates "Made" from `session` with `request`'s options and returns what
    /// was saved and said.
    private func created(
        _ f: RemoteProjectFixture, from session: SessionRuntime, name: String? = "Made", _ request: (inout ProjectWriteRequest) -> Void = { _ in }
    ) async throws -> (saved: Project, warnings: [String]) {
        var create = ProjectWriteRequest(name: name, layout: .fromSession(session.id))
        request(&create)
        let outcome = await f.store.createProjectForXPC(create)
        guard case .success(let reply) = outcome else { throw EditFailed(outcome: "\(outcome)") }
        return (try #require(f.store.projectStore.project(id: reply.id)), reply.warnings)
    }

    @Test func createWithPathMeasuresFromIt() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "site/web", "site/api", "site/repo")
        let site = f.base.path + "/site"
        let session = try session(f, [
            PaneRuntime(tabs: [localTab(site + "/web", title: "build"), localTab(site + "/api")]),
            view(.gitStatus, GitStatusPaneContent(directoryPath: site + "/repo")),
        ])
        session.tree.root.firstLeafPane.tabs[1].projectStartupCommand = "make"
        let (saved, warnings) = try await created(f, from: session) { $0.rootPath = site }
        #expect(saved.rootPath == site)
        #expect(saved.layout.panes[0].tabs == [ProjectTab(title: "build", workingDirectory: "web"), ProjectTab(workingDirectory: "api", startupCommand: "make")])
        #expect(repositories(saved) == ["repo"])
        #expect(saved.approvedCommandsHash == nil)
        #expect(warnings.isEmpty)
    }

    @Test func createWithPathNamesTheTabOutsideIt() async throws {
        for outside in [0, 1] {
            let f = try plain()
            defer { f.tearDown() }
            try makeFolders(f, "site/web")
            var tabs = [localTab(f.base.path + "/site/web", title: "build")]
            tabs.insert(localTab("/opt/elsewhere", title: "logs"), at: outside)
            let (saved, warnings) = try await created(f, from: session(f, tabs: tabs)) { $0.rootPath = f.base.path + "/site" }
            #expect(folders(saved) == (outside == 0 ? [".", "web"] : ["web", "."]))
            #expect(warnings == ["layout.panes[0].tabs[\(outside)].cwd: " + Self.resetTab])
        }
    }

    @Test func createWithPathFromTheHomeFolderHasNoHomeWarning() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "web")
        let session = try session(f, tabs: [localTab(NSHomeDirectory(), title: "home"), localTab(f.base.path + "/web")])
        let (saved, warnings) = try await created(f, from: session) { $0.rootPath = f.base.path }
        #expect(folders(saved) == [".", "web"])
        #expect(warnings == ["layout.panes[0].tabs[0].cwd: " + Self.resetTab])
    }

    /// The home folder only stands in for a folder nobody knows.
    @Test func createFromAnUnknownFolderNeverSavesTheHomeFolder() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, [
            PaneRuntime(tabs: [localTab(nil), remoteTab("/Users/ann/dev/app")]),
            view(.gitStatus, GitStatusPaneContent(directoryPath: NSHomeDirectory() + "/dev/other")),
        ])
        let request = ProjectWriteRequest(name: "Made", layout: .fromSession(session.id))
        guard case .failure(let message) = await f.store.createProjectForXPC(request) else { Issue.record("saved"); return }
        #expect(message.hasPrefix("path: Batty could not tell which folder"))
        #expect(f.store.projectStore.projects.map(\.id) == [f.project.id])

        let (saved, _) = try await created(f, from: session) { $0.remoteRoot = "~/x" }
        #expect(saved.rootPath == here("~/x") && repositories(saved) == [nil])
    }

    /// Belfry hasn't said where the Tab is, so the matching folder here is
    /// this Mac's home.
    @Test func aServerSessionInAnUnknownFolderMeasuresNothingFromHome() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, [
            PaneRuntime(tabs: [remoteTab()]),
            view(.gitStatus, GitStatusPaneContent(directoryPath: NSHomeDirectory() + "/dev/other")),
        ])
        let draft = newDraft(f, session)
        #expect(draft.rootPath == "" && !draft.rootNeedsChoosing)
        #expect(repositories(draft.makeProject()) == [nil])
    }

    @Test func createWithRemoteRootMeasuresFromIt() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let (saved, warnings) = try await created(f, from: serverSession(f)) { $0.remoteRoot = "/srv" }
        #expect(saved.rootPath == "/srv")
        #expect(folders(saved) == ["app/web", "app/api"])
        #expect(repositories(saved) == ["app/repo"])
        #expect(warnings == [Self.notHere])

        let home = try session(f, tabs: [remoteTab("/Users/ann/dev/app/web"), remoteTab("/Users/ann/dev/app/api")])
        let (inHome, _) = try await created(f, from: home, name: "Home") { $0.remoteRoot = "~/dev" }
        #expect(folders(inHome) == ["app/web", "app/api"])
        #expect(inHome.rootPath == here("~/dev"))
    }

    @Test func createWithoutANameTakesItFromThePath() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "site/web")
        for (folder, name) in [("site", "outer"), ("site/web", "inner")] {
            try Data("{\"name\": \"\(name)\"}".utf8).write(to: f.base.appendingPathComponent(folder + "/package.json"))
        }
        let session = try session(f, tabs: [localTab(f.base.path + "/site/web", title: "build")])
        session.title = "Session 1"
        let (saved, _) = try await created(f, from: session, name: nil) { $0.rootPath = f.base.path + "/site" }
        #expect(saved.name == "outer")
        #expect(folders(saved) == ["web"])
    }

    @Test func createWithoutPathIsUnchanged() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "src")
        let session = try session(f, tabs: [localTab(f.base.path, title: "build"), localTab(f.base.path + "/src")])
        session.tree.root.firstLeafPane.tabs[0].projectStartupCommand = "make"
        let (saved, warnings) = try await created(f, from: session)
        let expected = Project(
            id: saved.id, name: "Made", rootPath: f.base.path, color: .pink,
            layout: ProjectLayout(
                root: .pane(ProjectPane(kind: .terminal, tabs: [
                    ProjectTab(title: "build", workingDirectory: ".", startupCommand: "make"), ProjectTab(workingDirectory: "src"),
                ], activeTab: 0)),
                preset: .singlePane, focusedSlot: 0),
            runStartupCommandsOnOpen: true, modifiedAt: saved.modifiedAt)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        #expect(String(decoding: try encoder.encode(saved), as: UTF8.self) == String(decoding: try encoder.encode(expected), as: UTF8.self))
        #expect(warnings.isEmpty)
    }

    @Test func createWithARelativePathSavesNothing() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try serverSession(f)
        let request = ProjectWriteRequest(name: "Made", rootPath: "site", layout: .fromSession(session.id))
        guard case .failure(let message) = await f.store.createProjectForXPC(request) else { Issue.record("saved"); return }
        #expect(message.hasPrefix("path:"), "\(message)")
        #expect(f.store.projectStore.projects.map(\.id) == [f.project.id])
        #expect(session.projectID == nil)
    }

    @Test func savedProjectOpensItsTabsUnderThePath() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "site/web", "site/api")
        let original = ["/site/web", "/site/api"].map { f.base.path + $0 }
        let session = try session(f, tabs: original.map { localTab($0) })
        let (saved, _) = try await created(f, from: session) { $0.rootPath = f.base.path + "/site" }
        let opened = try f.store.openProject(id: saved.id, mode: .openNew).session
        #expect(opened.tree.allPanes.flatMap(\.tabs).map(SessionProjectCapture.workingDirectory(of:)) == original.map(Project.standardizedRoot))
    }

    // MARK: - A remote Tab in a Session of this Mac

    private static func cwd(_ tab: Int) -> String { "layout.panes[0].tabs[\(tab)].cwd: " }

    /// `site` with `src` and `web`, each with another name in its project file.
    private func makeSite(_ f: RemoteProjectFixture) throws -> String {
        try makeFolders(f, "site/src", "site/web")
        for (folder, name) in [("site", "local-site"), ("site/src", "local-src"), ("site/web", "local-web")] {
            try Data("{\"name\": \"\(name)\"}".utf8).write(to: f.base.appendingPathComponent(folder + "/package.json"))
        }
        return f.base.path + "/site"
    }

    /// Stores `f.project` with nothing at its default
    /// and links `session` to it.
    private func storeLocalProject(_ f: RemoteProjectFixture, _ session: SessionRuntime, root: String) throws -> Project {
        var project = f.project
        project.color = .pink
        project.symbol = .hammer
        project.isShared = true
        project.runStartupCommandsOnOpen = true
        project.rootPath = root
        try f.store.projectStore.upsert(project)
        session.linkProject(id: project.id, symbol: nil, symbolName: nil)
        session.setProjectBase(project)
        session.title = project.name
        return try #require(f.store.projectStore.project(id: project.id))
    }

    @Test func aRemoteTabInAMixedSessionIsTheProjectsFolderWithANote() throws {
        let f = try plain()
        defer { f.tearDown() }
        let site = try makeSite(f)
        let session = try session(f, tabs: [localTab(site), localTab(site + "/src", title: "build"), remoteTab(site + "/web", title: "there"), remoteTab("/opt/x")])
        let model = editor(f, newDraft(f, session))
        let draft = try #require(model.draft)
        #expect(draft.rootPath == site)
        #expect(draft.layout.panes.flatMap(\.tabs) == [
            ProjectTab(workingDirectory: "."), ProjectTab(title: "build", workingDirectory: "src"),
            ProjectTab(title: "there", workingDirectory: "."), ProjectTab(workingDirectory: "."),
        ])
        #expect(model.validate().warnings == [.tabDirectory(slot: 0, tab: 2): Self.resetTab, .tabDirectory(slot: 0, tab: 3): Self.resetTab])
    }

    @Test func aServerPathIsNeverResolvedHere() throws {
        let f = try plain()
        defer { f.tearDown() }
        let site = try makeSite(f)
        let link = f.base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: site + "/web"))
        let draft = newDraft(f, try session(f, tabs: [localTab(site), remoteTab(link.path)]))
        #expect(folders(draft) == [".", "."])
        #expect(draft.captureNotes[.tabDirectory(slot: 0, tab: 1)] == Self.resetTab)
    }

    @Test func aRemoteTabWithNoReportedFolderIsNamedToo() throws {
        let f = try plain()
        defer { f.tearDown() }
        let site = try makeSite(f)
        for tab in [remoteTab(belfry: site + "/web"), remoteTab(created: site + "/web"), remoteTab()] {
            let draft = newDraft(f, try session(f, tabs: [localTab(site + "/src"), tab]))
            #expect(folders(draft) == [".", "."])
            #expect(draft.captureNotes[.tabDirectory(slot: 0, tab: 1)] == Self.resetTab)
        }
    }

    @Test func updateOfALocalProjectNamesItsRemoteTabs() throws {
        let f = try plain()
        defer { f.tearDown() }
        let site = try makeSite(f)
        let session = try session(f, tabs: [localTab(site + "/src"), remoteTab(site + "/web", title: "there")])
        let stored = try storeLocalProject(f, session, root: site)
        let model = editor(f, SaveSessionAsProject.draft(for: session, destination: .update(stored.id), store: f.store))
        #expect(model.validate().warnings == [.tabDirectory(slot: 0, tab: 1): Self.resetTab])
        var expected = stored
        let made = try #require(model.draft?.makeProject())
        expected.layout = made.layout
        expected.modifiedAt = made.modifiedAt
        #expect(made == expected)
        #expect(folders(made) == ["src", "."])
        #expect(f.store.projectStore.project(id: stored.id) == stored)
    }

    @Test func editOfALocalProjectNamesItsRemoteTabs() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let other = try decoy(f)
        try makeFolders(f, "src", "web")
        let mixed = try session(f, tabs: [localTab(f.base.path + "/src"), remoteTab(f.base.path + "/web", title: "there"), remoteTab("/opt/secret")])
        let (saved, warnings) = try await editReply(f, from: mixed)
        #expect(folders(saved) == ["src", ".", "."])
        #expect(warnings == [Self.cwd(1) + Self.resetTab, Self.cwd(2) + Self.resetTab])
        #expect(!warnings.contains { $0.contains(f.base.path) || $0.contains("secret") })
        #expect(f.store.projectStore.project(id: other.id) == other)
    }

    @Test func createOfAMixedSessionNamesItsRemoteTabs() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let site = try makeSite(f)
        let session = try session(f, tabs: [localTab(site), localTab(site + "/src"), remoteTab(site + "/web", title: "there")])
        let (saved, warnings) = try await created(f, from: session)
        #expect(folders(saved) == [".", "src", "."])
        #expect(saved.rootPath == site && saved.hosts.isEmpty)
        #expect(warnings == [Self.cwd(2) + Self.resetTab])
    }

    // MARK: - The name of a Session on one server

    /// The new draft's name for an unnamed Session, and the folders on this
    /// Mac that were asked for a name.
    private func suggestion(_ f: RemoteProjectFixture, _ tabs: [TabRuntime], title: String = "Session 1") throws -> (name: String, asked: [String]) {
        let session = try session(f, tabs: tabs)
        session.title = title
        var asked: [String] = []
        let draft = SaveSessionAsProject.draft(for: session, destination: .newProject, store: f.store, nameForRoot: { asked.append($0); return "local" })
        return (draft.name, asked)
    }

    @Test func aServerSessionIsNamedAfterItsFolderThere() throws {
        let f = try plain()
        defer { f.tearDown() }
        let site = try makeSite(f)
        for (tabs, name) in [
            ([remoteTab("/srv/app")], "app"), ([remoteTab(created: "~/dev/app")], "app"), ([remoteTab(site)], "site"),
            ([remoteTab("/srv/shop/web"), remoteTab("/srv/shop/api")], "shop"),
        ] {
            let (suggested, asked) = try suggestion(f, tabs)
            #expect(suggested == name)
            #expect(asked.isEmpty)
        }
        let session = try session(f, tabs: [remoteTab(site)])
        session.title = "Session 1"
        #expect(SaveSessionAsProject.draft(for: session, destination: .newProject, store: f.store).name == "site")
    }

    @Test func createWithoutANameReadsNoNameHere() async throws {
        let options: [(name: String, option: (RemoteProjectFixture) -> (inout ProjectWriteRequest) -> Void)] = [
            ("site", { _ in { _ in } }),
            ("src", { f in { $0.rootPath = f.base.path + "/site/src" } }),
            ("site", { _ in { $0.opensOn = "this-mac" } }),
        ]
        for (name, option) in options {
            let f = try plain()
            defer { f.tearDown() }
            let session = try session(f, tabs: [remoteTab(try makeSite(f))])
            session.title = "Session 1"
            #expect(try await created(f, from: session, name: nil, option(f)).saved.name == name)
        }
    }

    @Test func aServerHomeOrTopFolderGivesNoName() throws {
        let f = try plain()
        defer { f.tearDown() }
        let tabs = [
            remoteTab(created: "~"), remoteTab("/"), remoteTab(), remoteTab("/Users/ann"), remoteTab(belfry: "/data/ann", home: "/data/ann"),
            remoteTab("/srv"), remoteTab("/tmp"), remoteTab("/private/tmp"),
        ]
        for tab in tabs {
            let folder = SessionTerminalHome.remoteFolder(of: tab) ?? "none"
            let (name, asked) = try suggestion(f, [tab])
            #expect(name == ProjectEditorViewModel.untitledName, "\(folder)")
            #expect(asked.isEmpty, "\(folder)")
        }
    }

    @Test func aServerFolderNameIsCleaned() throws {
        let f = try plain()
        defer { f.tearDown() }
        #expect(try suggestion(f, [remoteTab(belfry: "/srv/ a\u{1B}p\u{202E}p ")]).name == "app")
        #expect(try suggestion(f, [remoteTab(belfry: "/srv/app/\u{202E}")]).name == ProjectEditorViewModel.untitledName)
    }

    @Test func aNamedServerSessionKeepsItsName() throws {
        let f = try plain()
        defer { f.tearDown() }
        #expect(try suggestion(f, [remoteTab("/srv/app")], title: "Website").name == "Website")
    }

    @Test func aTakenServerNameGetsANumber() throws {
        let f = try plain()
        defer { f.tearDown() }
        try f.store.projectStore.upsert(Project(name: "App", rootPath: f.base.path))
        #expect(try suggestion(f, [remoteTab("/srv/app")]).name == "app 2")
    }

    private func editor(_ f: RemoteProjectFixture, _ draft: ProjectDraft) -> ProjectEditorViewModel {
        let model = ProjectEditorViewModel(
            store: f.store.projectStore, backgrounds: f.store.projectBackgrounds, featureFlags: f.store.featureFlags)
        ProjectEditorWindowController.connectSaves(of: model, to: f.store)
        model.requestNavigation(.newDraft(draft))
        return model
    }
}
