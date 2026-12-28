// SaveRemoteSessionAsProjectTests.swift

import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit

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

    private func folders(_ draft: ProjectDraft) -> [String] {
        draft.layout.panes.flatMap(\.tabs).map(\.workingDirectory)
    }

    private func plain() throws -> RemoteProjectFixture { try RemoteProjectFixture(plainSession: true, remoteViews: true) }

    // MARK: - Draft

    @Test func oneServerSessionFillsInServerFolderAndOpenOn() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app", title: "build")])
        let draft = newDraft(f, session)
        #expect(draft.remote == ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app"))
        #expect(draft.opensOn == .remote)
        #expect(draft.name == "Website")
        #expect(draft.color == .pink)
        #expect(draft.layout.panes.flatMap(\.tabs) == [ProjectTab(title: "build", workingDirectory: ".")])
        #expect(draft.captureNotes.isEmpty)
        #expect(!draft.rootNeedsChoosing)
    }

    @Test func tabFoldersAreRelativeToTheCommonParent() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, [
            PaneRuntime(tabs: [remoteTab("/srv/app/web/src"), remoteTab("/srv/app/web")]),
            PaneRuntime(tabs: [remoteTab("/srv/app/api")]),
        ])
        let draft = newDraft(f, session)
        #expect(draft.remote?.rootPath == "/srv/app")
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
        _ = try f.store.openProject(id: saved.id, mode: .openNew)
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

    @Test func localAndRemoteTabsFillInNoServerAndSayWhy() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app"), localTab(f.base.path + "/src")])
        let draft = newDraft(f, session)
        #expect(draft.remote == nil)
        #expect(draft.opensOn == .thisMac)
        #expect(draft.captureNotes[.remoteServer]?.hasPrefix("This Session has terminals on more than one computer") == true)
        #expect(draft.rootPath == f.base.path + "/src")
        #expect(!draft.rootNeedsChoosing)
    }

    @Test func twoServersFillInNoServerAndAskForTheRoot() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app"), remoteTab("/srv/app", on: Self.rimu)])
        let model = editor(f, newDraft(f, session))
        #expect(model.draft?.remote == nil)
        #expect(model.validate().warnings[.remoteServer] != nil)
        #expect(model.validate().errors[.root]?.hasPrefix("Batty could not tell which folder") == true)
        #expect(!model.canSave)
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

    @Test func gateOffOrUnpairedServerFillsInNothing() throws {
        let off = try RemoteProjectFixture(optIn: false, plainSession: true)
        defer { off.tearDown() }
        let unpaired = try RemoteProjectFixture(plainSession: true, servers: [RemoteProjectOpenTests.rimu])
        defer { unpaired.tearDown() }
        for f in [off, unpaired] {
            let draft = newDraft(f, try session(f, tabs: [remoteTab("/srv/app")]))
            #expect(draft.remote == nil)
            #expect(draft.opensOn == .thisMac)
            #expect(draft.captureNotes[.remoteServer] == nil)
        }
        let mixed = newDraft(off, try session(off, tabs: [remoteTab("/srv/app"), localTab(off.base.path)]))
        #expect(mixed.captureNotes[.remoteServer] == nil)
    }

    @Test func unloadedServerListTrustsTheTab() throws {
        let f = try RemoteProjectFixture(plainSession: true, servers: nil)
        defer { f.tearDown() }
        let named = RemoteServerRef(pin: "aa11", name: "gordon.local")
        let draft = newDraft(f, try session(f, tabs: [remoteTab("/srv/app", on: named)]))
        #expect(draft.remote == ProjectRemote(serverKeyHash: "aa11", serverName: "gordon.local", rootPath: "/srv/app"))
        #expect(draft.opensOn == .remote)
    }

    // MARK: - Remote folder

    @Test func belfryFolderIsUsedWhenTheShellReportsNone() throws {
        let f = try plain()
        defer { f.tearDown() }
        let draft = newDraft(f, try session(f, tabs: [remoteTab(belfry: "/srv/belfry", created: "/srv/created")]))
        #expect(draft.remote?.rootPath == "/srv/belfry")
    }

    @Test func createdFolderIsUsedWhenNothingIsReported() throws {
        let f = try plain()
        defer { f.tearDown() }
        let draft = newDraft(f, try session(f, tabs: [remoteTab(created: "~/created")]))
        #expect(draft.remote?.rootPath == "~/created")
        #expect(draft.captureNotes.isEmpty)
    }

    @Test func reportedFolderWinsOverBelfryAndCreatedFolders() throws {
        let f = try plain()
        defer { f.tearDown() }
        let draft = newDraft(f, try session(f, tabs: [remoteTab("/srv/shell", belfry: "/srv/belfry", created: "/srv/created")]))
        #expect(draft.remote?.rootPath == "/srv/shell")
    }

    @Test func tildeAndAbsoluteFoldersShareAParent() throws {
        let f = try plain()
        defer { f.tearDown() }
        let byPath = newDraft(f, try session(f, tabs: [remoteTab(created: "~/dev/app/api"), remoteTab("/Users/ann/dev/app/web")]))
        #expect(byPath.remote?.rootPath == "/Users/ann/dev/app")
        #expect(folders(byPath) == ["api", "web"])
        #expect(byPath.captureNotes.isEmpty)

        let byHome = newDraft(f, try session(f, tabs: [remoteTab(created: "~/app"), remoteTab(belfry: "/root/web", home: "/root")]))
        #expect(byHome.remote?.rootPath == "/root")
        #expect(folders(byHome) == ["app", "web"])

        let tildeOnly = newDraft(f, try session(f, tabs: [remoteTab(created: "~/dev/a"), remoteTab(created: "~/dev/b")]))
        #expect(tildeOnly.remote?.rootPath == "~/dev")
        #expect(folders(tildeOnly) == ["a", "b"])

        let unknownHome = newDraft(f, try session(f, tabs: [remoteTab(created: "~/dev/a"), remoteTab("/srv/b")]))
        #expect(unknownHome.remote?.rootPath == "~/dev/a")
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
        #expect(draft.remote?.rootPath == "/Volumes/External/dev/app")
        #expect(folders(draft) == [".", "."])
        #expect(Array(draft.captureNotes.keys) == [.tabDirectory(slot: 0, tab: 0)])
    }

    @Test func anUnknownServerFolderLeavesTheRootEmpty() throws {
        let f = try plain()
        defer { f.tearDown() }
        let model = editor(f, newDraft(f, try session(f, tabs: [remoteTab(title: "one"), remoteTab()])))
        #expect(model.draft?.remote?.rootPath == "")
        #expect(model.draft?.opensOn == .remote)
        #expect(model.draft?.rootPath == "")
        #expect(model.draft?.captureNotes.isEmpty == true)
        #expect(model.validate().errors == [.remoteFolder: "Enter the folder on gordon."])
        #expect(model.save() == nil)
        model.setRemoteRoot("/srv/app")
        #expect(model.save()?.remote?.rootPath == "/srv/app")
    }

    @Test func oneUnknownFolderKeepsTheOthersAndNotesIt() throws {
        let f = try plain()
        defer { f.tearDown() }
        let draft = newDraft(f, try session(f, tabs: [remoteTab("/srv/app/web"), remoteTab(), remoteTab("/srv/app/api")]))
        #expect(draft.remote?.rootPath == "/srv/app")
        #expect(folders(draft) == ["web", ".", "api"])
        #expect(Array(draft.captureNotes.keys) == [.tabDirectory(slot: 0, tab: 1)])
    }

    // MARK: - Local root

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

    @Test func aMirroredFolderIsFilledInOnlyWhenItExists() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app/web"), remoteTab("/srv/app/api")])
        func draft(exists: Bool, place: SaveSessionAsProject.NewProjectPlace = .init()) -> ProjectDraft {
            SaveSessionAsProject.draft(for: session, destination: .newProject, place: place, store: f.store,
                                       directoryExists: { exists && $0 == "/srv/app" }, nameForRoot: { _ in nil })
        }
        #expect(draft(exists: true).rootPath == "/srv/app")
        #expect(draft(exists: false).rootPath == "")
        #expect(draft(exists: false, place: .init(root: "/chosen/gone")).rootPath == "/chosen/gone")
        #expect(folders(draft(exists: false)) == ["web", "api"], "still measured on the server")
        #expect(draft(exists: false).captureNotes.isEmpty)
    }

    @Test func aServerSessionWithNoMatchingFolderHereSavesWithoutAFolder() throws {
        let f = try plain()
        defer { f.tearDown() }
        let missing = f.base.path + "/not-here"
        let model = editor(f, newDraft(f, try session(f, tabs: [remoteTab(missing)])))
        #expect(model.validate().errors.isEmpty)
        #expect(model.validate().warnings[.root] == nil)
        #expect(model.save()?.rootPath == "")
        #expect(!FileManager.default.fileExists(atPath: missing))
    }

    @Test func switchingToThisMacWarnsAboutTheFolderButSaves() throws {
        let f = try plain()
        defer { f.tearDown() }
        let model = editor(f, newDraft(f, try session(f, tabs: [remoteTab(f.base.path + "/not-here")])))
        #expect(model.canSave)
        model.setOpensOn(.thisMac)
        #expect(model.validate().warnings[.root] == "There is no folder on this Mac. Batty asks for one when the Project opens here.")
        #expect(model.canSave)
    }

    // MARK: - Update Project

    @Test func updatingWithoutAFolderNeverTakesALocalTabsFolder() throws {
        let f = try plain()
        defer { f.tearDown() }
        var project = f.project
        project.rootPath = ""
        project.remote = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app")
        try f.store.projectStore.upsert(project)
        let session = try session(f, tabs: [localTab(f.base.path), remoteTab("/srv/app/web")])
        session.projectID = project.id
        let draft = SaveSessionAsProject.draft(for: session, destination: .update(project.id), store: f.store)
        #expect(draft.rootPath == "")
        #expect(folders(draft) == [".", "web"])
        #expect(Array(draft.captureNotes.keys) == [.tabDirectory(slot: 0, tab: 0)])
    }

    @Test func updateNeverChangesRemoteOrOpenOn() throws {
        let elsewhere = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv")
        for (remote, opensOn) in [(nil, ProjectOpensOn.thisMac), (elsewhere, .thisMac), (elsewhere, .remote)] {
            let f = try plain()
            defer { f.tearDown() }
            var project = f.project
            project.remote = remote
            project.opensOn = opensOn
            try f.store.projectStore.upsert(project)
            let session = try session(f, tabs: [remoteTab("/srv/app/web"), remoteTab(created: "/srv/app/api")])
            session.linkProject(id: project.id, symbol: nil, symbolName: nil)
            let draft = SaveSessionAsProject.draft(for: session, destination: .update(project.id), store: f.store)
            #expect(draft.remote == remote)
            #expect(draft.opensOn == opensOn)
            #expect(draft.rootPath == project.rootPath)
            #expect(draft.captureNotes[.remoteServer] == nil)
            if opensOn == .remote {
                #expect(folders(draft) == ["app/web", "app/api"], "the created-in folder is kept too")
            }
        }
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

    @Test func savingAsThisMacLeavesNoServerHome() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab(f.base.path)])
        session.linkProject(id: f.project.id, symbol: nil, symbolName: nil)
        session.remoteHome = SessionRemoteHome(server: Self.gordon, folder: "/old", localRoot: nil)
        let model = editor(f, newDraft(f, session))
        model.setOpensOn(.thisMac)
        let saved = try #require(model.save())
        #expect(session.projectID == saved.id)
        #expect(session.remoteHome == nil)
    }

    @Test func saveAsNewFromAOneOffServerDropsTheOldOverride() throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app/web"), remoteTab("/srv/app/api")])
        session.linkProject(id: f.project.id, symbol: nil, symbolName: nil)
        session.remoteOverride = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv")
        let saved = try #require(editor(f, newDraft(f, session)).save())
        #expect(session.remoteOverride == nil)
        #expect(session.remoteHome?.folder == "/srv/app")
        let update = SaveSessionAsProject.draft(for: session, destination: .update(saved.id), store: f.store)
        #expect(folders(update) == ["web", "api"])
        #expect(update.remote == saved.remote)
    }

    @Test func updatingAOneOffSessionKeepsItsServer() throws {
        let f = try plain()
        defer { f.tearDown() }
        var project = f.project
        project.rootPath = f.base.path
        project.opensOn = .thisMac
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
        #expect(saved.approvedCommandsHash == nil)
        #expect(ProjectStartupTrust.decide(saved) != .runWithoutPrompt)
    }

    @Test func choosingAServerClearsTheMixedNote() throws {
        let f = try plain()
        defer { f.tearDown() }
        let model = editor(f, newDraft(f, try session(f, tabs: [remoteTab("/srv/app"), localTab(f.base.path)])))
        #expect(model.validate().warnings[.remoteServer] != nil)
        model.setRemoteServer(pin: "aa11")
        #expect(model.draft?.remote?.serverKeyHash == "aa11")
        #expect(model.validate().warnings[.remoteServer] == nil)
    }

    // MARK: - batty project create --from-session

    @Test func createFromSessionSavesTheServer() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, tabs: [remoteTab("/srv/app/web"), remoteTab("/srv/app/api")])
        let outcome = await f.store.createProjectForXPC(ProjectWriteRequest(name: "Made", layout: .fromSession(session.id)))
        guard case .success(let reply) = outcome else { Issue.record("\(outcome)"); return }
        #expect(reply.remote == ProjectRemotePayload(server: "gordon", pin: "aa11", rootPath: "/srv/app"))
        #expect(reply.opensOn == "remote")
        let saved = try #require(f.store.projectStore.project(named: "Made"))
        #expect(saved.opensRemotely)
        #expect(saved.layout.panes.flatMap(\.tabs).map(\.workingDirectory) == ["web", "api"])
        #expect(session.remoteHome?.server == Self.gordon)
    }

    @Test func createFromSessionWithRemoteOptionsWins() async throws {
        let f = try RemoteProjectFixture(plainSession: true, servers: [RemoteProjectFixture.gordon, RemoteProjectOpenTests.rimu])
        defer { f.tearDown() }
        let remote = try session(f, tabs: [remoteTab("/srv/app")])
        let chosen = await f.store.createProjectForXPC(ProjectWriteRequest(name: "Chosen", layout: .fromSession(remote.id), remoteServer: "rimu", remoteRoot: "/srv/other"))
        guard case .success(let reply) = chosen else { Issue.record("\(chosen)"); return }
        #expect(reply.remote == ProjectRemotePayload(server: "rimu", pin: "bb22", rootPath: "/srv/other"))

        let mixed = try session(f, tabs: [remoteTab("/srv/app"), localTab(f.base.path)])
        let plain = await f.store.createProjectForXPC(ProjectWriteRequest(name: "Mixed", layout: .fromSession(mixed.id)))
        guard case .success(let noted) = plain else { Issue.record("\(plain)"); return }
        #expect(noted.remote == nil)
        #expect(noted.warnings.contains { $0.hasPrefix("remote: This Session has terminals") })
        let named = await f.store.createProjectForXPC(ProjectWriteRequest(name: "Named", layout: .fromSession(mixed.id), remoteServer: "gordon"))
        guard case .success(let quiet) = named else { Issue.record("\(named)"); return }
        #expect(quiet.remote?.server == "gordon")
        #expect(!quiet.warnings.contains { $0.hasPrefix("remote: ") })
    }

    @Test func createFromSessionKeepsTheFolderUnlessOptionsSayOtherwise() async throws {
        let f = try RemoteProjectFixture(plainSession: true, servers: [RemoteProjectFixture.gordon, RemoteProjectOpenTests.rimu])
        defer { f.tearDown() }
        // The path is on this Mac, so a Project that opens here can be saved.
        let folder = f.base.path
        let cases: [(name: String, server: String, opensOn: String?, pin: String, expected: String)] = [
            ("Same", "gordon", nil, "aa11", "remote"),
            ("Here", "gordon", "this-mac", "aa11", "this-mac"),
            ("Other", "rimu", nil, "bb22", "remote"),
        ]
        for c in cases {
            let session = try session(f, tabs: [remoteTab(folder + "/web"), remoteTab(folder + "/api")])
            let outcome = await f.store.createProjectForXPC(ProjectWriteRequest(
                name: c.name, layout: .fromSession(session.id), remoteServer: c.server, opensOn: c.opensOn))
            guard case .success(let reply) = outcome else { Issue.record("\(c.name): \(outcome)"); continue }
            #expect(reply.remote == ProjectRemotePayload(server: c.server, pin: c.pin, rootPath: folder), "\(c.name)")
            #expect(reply.opensOn == c.expected, "\(c.name)")
            #expect(try savedFolders(f, c.name) == ["web", "api"], "\(c.name)")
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

    /// Stores `f.project` with these fields, edits it from `session` and
    /// returns what was saved.
    private func edited(
        _ f: RemoteProjectFixture, from session: SessionRuntime, root: String? = nil, remote: ProjectRemote?, opensOn: ProjectOpensOn,
        _ request: (inout ProjectWriteRequest) -> Void = { _ in }
    ) async throws -> Project {
        var project = f.project
        project.rootPath = root ?? f.base.path
        project.remote = remote
        project.opensOn = opensOn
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

    @Test func editFromAnotherSessionMeasuresFromTheStoredRemoteFolder() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try serverSession(f)
        session.tree.root.firstLeafPane.tabs[1].projectStartupCommand = "make"
        let saved = try await edited(f, from: session, remote: Self.srv, opensOn: .remote)
        #expect(saved.layout.panes.map(\.kind) == [.terminal, .gitStatus])
        #expect(saved.layout.panes[0].tabs == [ProjectTab(title: "build", workingDirectory: "app/web"), ProjectTab(workingDirectory: "app/api", startupCommand: "make")])
        #expect(saved.layout.panes[1].repositoryPath == "app/repo")
        #expect(saved.remote == Self.srv)
        #expect(saved.opensOn == .remote)
        #expect(saved.rootPath == f.base.path)
        #expect(saved.name == "Batty")
    }

    @Test func editFromAServerSessionNeverSavesItsViewsAsLocal() async throws {
        for remote in [nil, Self.srv] {
            let f = try plain()
            defer { f.tearDown() }
            let saved = try await edited(f, from: serverSession(f), remote: remote, opensOn: .thisMac)
            #expect(saved.layout.panes.map(\.kind) == [.terminal])
            #expect(saved.layout.panes.flatMap(\.tabs).map(\.workingDirectory) == [".", "."])
            #expect(saved.remote == remote)
            #expect(saved.opensOn == .thisMac)
        }
    }

    @Test func editOfAProjectOnAnotherServerDropsTheViewsAndFolders() async throws {
        let f = try RemoteProjectFixture(plainSession: true, servers: [RemoteProjectFixture.gordon, RemoteProjectOpenTests.rimu])
        defer { f.tearDown() }
        let other = ProjectRemote(serverKeyHash: "bb22", serverName: "rimu", rootPath: "/srv")
        let saved = try await edited(f, from: serverSession(f), remote: other, opensOn: .remote)
        #expect(saved.layout.panes.map(\.kind) == [.terminal])
        #expect(saved.layout.panes.flatMap(\.tabs).map(\.workingDirectory) == [".", "."])
        #expect(saved.remote == other)
        #expect(saved.opensOn == .remote)
    }

    @Test func editFromALocalSessionMeasuresFromTheStoredRoot() async throws {
        let f = try plain()
        defer { f.tearDown() }
        for folder in ["web", "api"] {
            try FileManager.default.createDirectory(at: f.base.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let session = try session(f, tabs: [localTab(f.base.path + "/web"), localTab(f.base.path + "/api")])
        session.tree.root.firstLeafPane.tabs[0].projectStartupCommand = "make"
        let saved = try await edited(f, from: session, remote: nil, opensOn: .thisMac)
        #expect(saved.layout.panes.flatMap(\.tabs) == [ProjectTab(workingDirectory: "web", startupCommand: "make"), ProjectTab(workingDirectory: "api")])
        #expect(saved.rootPath == f.base.path)
    }

    /// The options of the same edit decide where the Project opens, so the
    /// layout is measured against the result.
    @Test func editOptionsApplyBeforeTheLayoutIsMeasured() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let here = try await edited(f, from: serverSession(f), remote: Self.srv, opensOn: .remote) { $0.opensOn = "this-mac" }
        #expect(here.layout.panes.map(\.kind) == [.terminal])

        let g = try plain()
        defer { g.tearDown() }
        let there = try await edited(g, from: serverSession(g), remote: nil, opensOn: .thisMac) {
            $0.remoteServer = "gordon"
            $0.remoteRoot = "/srv/app"
            $0.opensOn = "remote"
        }
        #expect(there.layout.panes.flatMap(\.tabs).map(\.workingDirectory) == ["web", "api"])
        #expect(there.layout.panes.last?.repositoryPath == "repo")

        let h = try plain()
        defer { h.tearDown() }
        let local = try session(h, tabs: [localTab(h.base.path + "/web")])
        let moved = try await edited(h, from: local, root: NSHomeDirectory(), remote: nil, opensOn: .thisMac) { $0.rootPath = h.base.path }
        #expect(moved.layout.panes.flatMap(\.tabs).map(\.workingDirectory) == ["web"])
    }

    // MARK: - What batty project edit --from-session says and measures from

    private static let resetTab = "This Tab was working outside the root folder, so it is set to the root. Choose a folder inside the root to change it."
    private static let resetServerTab = "This Tab was working on another server or outside the Project's folder there, so it is set to that folder."

    private func view(_ kind: PaneContentKind, on server: RemoteServerRef? = nil, _ content: any PaneContentLifecycle) -> PaneRuntime {
        PaneRuntime(kind: kind, source: server.map(PaneSource.server) ?? .thisMac, isSessionSelected: false, contentFactory: { _ in content })
    }

    private func makeFolders(_ f: RemoteProjectFixture, _ names: String...) throws {
        for name in names {
            try FileManager.default.createDirectory(at: f.base.appendingPathComponent(name), withIntermediateDirectories: true)
        }
    }

    /// Stores `f.project` with these fields, makes `session` one of its own
    /// when `own`, edits the Project from it and returns what was saved and said.
    private func editReply(
        _ f: RemoteProjectFixture, from session: SessionRuntime, own: Bool = false, override: ProjectRemote? = nil,
        remote: ProjectRemote? = nil, opensOn: ProjectOpensOn = .thisMac, background: TerminalBackgroundSettings? = nil,
        _ request: (inout ProjectWriteRequest) -> Void = { _ in }
    ) async throws -> (saved: Project, warnings: [String]) {
        var project = f.project
        project.rootPath = f.base.path
        project.remote = remote
        project.opensOn = opensOn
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
        let (saved, warnings) = try await editReply(f, from: session, remote: Self.srv, opensOn: .remote)
        #expect(folders(saved) == ["app", ".", "."])
        #expect(warnings == [1, 2].map { "layout.panes[0].tabs[\($0)].cwd: " + Self.resetServerTab })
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

    private static let leftOut = "layout: left out 2 Panes that read a server the Project doesn't open on: Git Status (gordon), System Metrics (rimu)"

    @Test func editNamesTheViewsItLeavesOut() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let (saved, warnings) = try await editReply(f, from: sessionWithServerViews(f))
        #expect(saved.layout.panes.map(\.kind) == [.terminal])
        #expect(folders(saved) == [".", "api"])
        #expect(warnings == [Self.leftOut])

        let g = try plain()
        defer { g.tearDown() }
        try makeFolders(g, "app/repo")
        let (kept, one) = try await editReply(g, from: sessionWithServerViews(g), remote: Self.srv, opensOn: .remote)
        #expect(kept.layout.panes.map(\.kind) == [.gitStatus, .terminal])
        #expect(one == ["opens-on: 2 Tabs from this Mac will open on gordon.", "layout: left out 1 Pane that reads a server the Project doesn't open on: System Metrics (rimu)"])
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

    @Test func editFromTheProjectsOwnSessionMeasuresFromTheNewRemoteFolder() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let stored = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app")
        let (saved, warnings) = try await editReply(f, from: serverSession(f), own: true, remote: stored, opensOn: .remote) { $0.remoteRoot = "/srv" }
        #expect(saved.remote == Self.srv)
        #expect(folders(saved) == ["app/web", "app/api"])
        #expect(repositories(saved) == ["app/repo"])
        #expect(warnings.isEmpty)
    }

    @Test func editToTheOneOffServerMeasuresFromTheFinalFolder() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "app/repo")
        let session = try serverSession(f)
        let oneOff = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app")
        let (first, _) = try await editReply(f, from: session, own: true, override: oneOff) {
            $0.remoteServer = "gordon"
            $0.remoteRoot = "/srv"
            $0.opensOn = "remote"
        }
        #expect(first.remote == Self.srv && first.opensOn == .remote)
        #expect(session.remoteOverride == nil)
        #expect(session.remoteHome == SessionRemoteHome(server: Self.gordon, folder: "/srv", localRoot: f.base.path))
        let (second, warnings) = try await editAgain(f, from: session)
        for saved in [first, second] {
            #expect(folders(saved) == ["app/web", "app/api"])
            #expect(repositories(saved) == ["app/repo"])
        }
        #expect(warnings.isEmpty)
    }

    @Test func editToThisMacKeepsTheOwnSessionsFoldersAndViews() async throws {
        let stored = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app")
        for clear in [false, true] {
            let f = try plain()
            defer { f.tearDown() }
            try makeFolders(f, "web", "api", "repo")
            let (saved, warnings) = try await editReply(f, from: serverSession(f), own: true, remote: stored, opensOn: .remote) {
                if clear { $0.clearRemote = true } else { $0.opensOn = "this-mac" }
            }
            #expect(saved.opensOn == .thisMac)
            #expect(saved.remote == (clear ? nil : stored))
            #expect(folders(saved) == ["web", "api"])
            #expect(repositories(saved) == ["repo"])
            #expect(warnings == ["opens-on: 2 Tabs and 1 view from gordon will open on this Mac."])
        }
    }

    @Test func editFromAOneOffSessionWithoutRemoteOptionsKeepsItsFolder() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "site/web", "site/api", "site/repo")
        let session = try serverSession(f)
        let oneOff = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app")
        let (saved, warnings) = try await editReply(f, from: session, own: true, override: oneOff) { $0.rootPath = f.base.path + "/site" }
        #expect(saved.rootPath == f.base.path + "/site")
        #expect(saved.remote == nil)
        #expect(folders(saved) == ["web", "api"])
        #expect(repositories(saved) == ["repo"])
        #expect(session.remoteOverride == oneOff)
        #expect(warnings == ["opens-on: 2 Tabs and 1 view from gordon will open on this Mac."])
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
            try makeFolders(g, "app/repo")
            let (there, silent) = try await editReply(g, from: serverSession(g), own: own, remote: Self.srv, opensOn: .remote)
            #expect(folders(there) == ["app/web", "app/api"] && repositories(there) == ["app/repo"])
            #expect(silent.isEmpty)
        }
    }

    /// The root is on this Mac and `repo` isn't.
    @Test func editAndCreateDoNotWarnAboutAServerRepository() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let (saved, edit) = try await editReply(f, from: serverSession(f), remote: Self.srv, opensOn: .remote)
        #expect(repositories(saved) == ["app/repo"])
        #expect(edit.isEmpty)
        let (made, create) = try await created(f, from: serverSession(f)) { $0.rootPath = f.base.path }
        #expect(repositories(made) == ["repo"])
        #expect(create.isEmpty)
    }

    @Test func theEditorDoesNotWarnAboutAServerRepository() async throws {
        let f = try plain()
        defer { f.tearDown() }
        var draft = ProjectDraft(stored: f.project)
        draft.rootPath = f.base.path
        #expect(f.project.opensRemotely && f.project.layout.panes[1].repositoryPath == "repo")
        let model = editor(f, draft)
        await model.folderCheck?.value
        #expect(model.validate().warnings.isEmpty)
        model.setOpensOn(.thisMac)
        await model.folderCheck?.value
        #expect(model.validate().warnings[.repository(slot: 1)]?.hasPrefix("This folder does not exist yet") == true)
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
        let (_, warnings) = try await editReply(f, from: session, remote: ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app"), opensOn: .remote)
        #expect(warnings.count == 4)
        #expect(!warnings.contains { $0.contains("secret-place") || $0.contains("/srv") || $0.contains(f.base.path) })
    }

    // MARK: - More than one server

    private static let cedar = RemoteServerRef(pin: "cc33", name: "cedar")
    private static let gordonApp = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app")
    private static let rimuApp = ProjectRemote(serverKeyHash: "bb22", serverName: "rimu", rootPath: "/srv/app")
    private static let resetServerTabHere = CaptureTextTests.tabServer
    private static let resetServerViewHere = CaptureTextTests.viewServer

    private func twoServers() throws -> RemoteProjectFixture {
        let f = try RemoteProjectFixture(plainSession: true, remoteViews: true, servers: [RemoteProjectFixture.gordon, RemoteProjectOpenTests.rimu])
        // A Git Status folder is looked for here when the Project opens on this Mac.
        try makeFolders(f, "app/repo", "repo")
        return f
    }

    private func git(_ folder: String, on server: RemoteServerRef, _ f: RemoteProjectFixture) -> PaneRuntime {
        view(.gitStatus, on: server, GitStatusPaneContent(directoryPath: folder, server: server, data: f.data))
    }

    /// A Tab and a Git Status Pane on each of gordon and rimu, in
    /// `/srv/app`, and a view on cedar.
    private func twoServerSession(_ f: RemoteProjectFixture) throws -> SessionRuntime {
        let session = try session(f, [
            PaneRuntime(tabs: [remoteTab("/srv/app/web", title: "build"), remoteTab("/srv/app/api", on: Self.rimu)]),
            git("/srv/app/repo", on: Self.gordon, f), git("/srv/app/repo", on: Self.rimu, f),
            view(.systemMetrics, on: Self.cedar, SystemMetricsPaneContent(server: Self.cedar, data: f.data)),
        ])
        session.tree.root.firstLeafPane.tabs[1].projectStartupCommand = "make"
        return session
    }

    private static let leftOutCedar = ["layout: left out 1 Pane that reads a server the Project doesn't open on: System Metrics (cedar)"]

    @Test func editToAnotherServerKeepsWhatIsOnIt() async throws {
        let f = try twoServers()
        defer { f.tearDown() }
        let (saved, warnings) = try await editReply(f, from: twoServerSession(f), own: true, remote: Self.gordonApp, opensOn: .remote) { $0.remoteServer = "rimu" }
        #expect(saved.remote == Self.rimuApp && saved.opensRemotely)
        #expect(saved.layout.panes[0].tabs == [ProjectTab(title: "build", workingDirectory: "web"), ProjectTab(workingDirectory: "api", startupCommand: "make")])
        #expect(repositories(saved) == ["repo", "repo"])
        #expect(warnings == ["opens-on: 1 Tab and 1 view from gordon will open on rimu."] + Self.leftOutCedar)
    }

    @Test func editFromAOneOffKeepsWhatIsOnTheProjectsServer() async throws {
        let f = try twoServers()
        defer { f.tearDown() }
        let session = try twoServerSession(f)
        let (saved, warnings) = try await editReply(f, from: session, own: true, override: Self.rimuApp, remote: Self.srv, opensOn: .remote)
        #expect(saved.remote == Self.srv && saved.opensRemotely)
        #expect(saved.layout.panes[0].tabs == [ProjectTab(title: "build", workingDirectory: "app/web"), ProjectTab(workingDirectory: "api", startupCommand: "make")])
        #expect(repositories(saved) == ["app/repo", "repo"])
        #expect(warnings == ["opens-on: 1 Tab and 1 view from rimu will open on gordon."] + Self.leftOutCedar)
        #expect(session.remoteOverride == Self.rimuApp)
    }

    /// Update Project in the app takes the same capture.
    @Test func updateProjectFromAOneOffKeepsWhatIsOnTheProjectsServer() throws {
        let f = try twoServers()
        defer { f.tearDown() }
        var project = f.project
        project.remote = Self.srv
        project.opensOn = .remote
        try f.store.projectStore.upsert(project)
        let session = try twoServerSession(f)
        session.linkProject(id: project.id, symbol: nil, symbolName: nil)
        session.remoteOverride = Self.rimuApp
        let draft = SaveSessionAsProject.draft(for: session, destination: .update(project.id), store: f.store)
        #expect(folders(draft) == ["app/web", "api"])
        #expect(draft.layout.panes.filter { $0.kind == .gitStatus }.map(\.repositoryPath) == ["app/repo", "repo"])
        #expect(draft.captureNotes.isEmpty)
        #expect(draft.remote == Self.srv && draft.opensOn == .remote)
    }

    @Test func editFromAOneOffToAnotherServerMeasuresBothFromTheFinalFolder() async throws {
        let f = try twoServers()
        defer { f.tearDown() }
        let session = try twoServerSession(f)
        let (saved, warnings) = try await editReply(f, from: session, own: true, override: Self.rimuApp) {
            $0.remoteServer = "gordon"
            $0.remoteRoot = "/srv"
            $0.opensOn = "remote"
        }
        #expect(saved.remote == Self.srv && saved.opensRemotely)
        #expect(folders(saved) == ["app/web", "app/api"])
        #expect(repositories(saved) == ["app/repo", "app/repo"])
        #expect(warnings == ["opens-on: 1 Tab and 1 view from rimu will open on gordon."] + Self.leftOutCedar)
        #expect(session.remoteOverride == Self.rimuApp)
    }

    @Test func createOnAnotherServerKeepsTheViewsThatReadIt() async throws {
        let f = try twoServers()
        defer { f.tearDown() }
        let session = try session(f, [
            PaneRuntime(tabs: [remoteTab("/srv/app/web", title: "build"), remoteTab("/srv/app/api")]),
            git("/srv/app/repo", on: Self.gordon, f), git("/srv/app/repo", on: Self.rimu, f),
            view(.systemMetrics, on: Self.cedar, SystemMetricsPaneContent(server: Self.cedar, data: f.data)),
        ])
        let (saved, warnings) = try await created(f, from: session) {
            $0.rootPath = f.base.path
            $0.remoteServer = "rimu"
        }
        #expect(saved.remote == Self.rimuApp && saved.opensRemotely)
        #expect(folders(saved) == ["web", "api"])
        #expect(repositories(saved) == ["repo", "repo"])
        #expect(warnings == ["opens-on: 2 Tabs and 1 view from gordon will open on rimu."] + Self.leftOutCedar)
    }

    @Test func aKeptViewOutsideTheFolderIsNeverSaidToBeOnTheProjectsServer() async throws {
        let f = try twoServers()
        defer { f.tearDown() }
        let session = try session(f, [
            PaneRuntime(tabs: [remoteTab("/opt/x", title: "build"), remoteTab("/opt/x", on: Self.rimu)]),
            git("/opt/x", on: Self.gordon, f), git("/opt/x", on: Self.rimu, f),
        ])
        let (saved, warnings) = try await editReply(f, from: session, own: true, remote: Self.gordonApp, opensOn: .remote) { $0.remoteServer = "rimu" }
        #expect(folders(saved) == [".", "."])
        #expect(repositories(saved) == [nil, nil])
        #expect(warnings == [
            "layout.panes[0].tabs[0].cwd: " + Self.resetServerTab,
            "layout.panes[0].tabs[1].cwd: " + Self.resetServerTab,
            "layout.panes[1].repository: This view was showing a repository on another server or outside the Project's folder there, so it is set to that folder.",
            "layout.panes[2].repository: This view was showing a repository outside the Project's folder on the server, so it is set to that folder.",
        ])
    }

    /// The Project opens on this Mac, so `.` is its root here.
    @Test func resetServerFoldersNameTheRootWhenTheProjectOpensHere() async throws {
        let cases: [(name: String, override: ProjectRemote?, stored: ProjectRemote?, request: (inout ProjectWriteRequest) -> Void)] = [
            ("no-remote", nil, Self.gordonApp, { $0.clearRemote = true }),
            ("this-mac", nil, Self.gordonApp, { $0.opensOn = "this-mac" }),
            ("new folder", nil, Self.gordonApp, { $0.remoteRoot = "/srv/app/"; $0.opensOn = "this-mac" }),
            ("one-off", Self.gordonApp, nil, { _ in }),
        ]
        let expected = [
            "layout.panes[0].tabs[1].cwd: " + Self.resetServerTabHere,
            "layout.panes[0].tabs[2].cwd: " + Self.resetServerTabHere,
            "layout.panes[1].repository: " + Self.resetServerViewHere,
            "opens-on: 1 Tab from gordon will open on this Mac.",
        ]
        for c in cases {
            let f = try twoServers()
            defer { f.tearDown() }
            try makeFolders(f, "web")
            let session = try session(f, [
                PaneRuntime(tabs: [remoteTab("/srv/app/web", title: "build"), remoteTab("/opt/x"), remoteTab("/srv/app/web", on: Self.rimu)]),
                git("/opt/x", on: Self.gordon, f),
            ])
            let (saved, warnings) = try await editReply(
                f, from: session, own: true, override: c.override, remote: c.stored, opensOn: c.stored == nil ? .thisMac : .remote, c.request)
            #expect(!saved.opensRemotely, "\(c.name)")
            #expect(folders(saved) == ["web", ".", "."], "\(c.name)")
            #expect(repositories(saved) == [nil], "\(c.name)")
            #expect(warnings == expected, "\(c.name)")
        }
    }

    @Test func createThatOpensHereNamesTheRootForResetServerFolders() async throws {
        let f = try twoServers()
        defer { f.tearDown() }
        try makeFolders(f, "web")
        let outside = [PaneRuntime(tabs: [remoteTab("/srv/app/web", title: "build"), remoteTab("/opt/x")]), git("/opt/x", on: Self.gordon, f)]
        let (here, both) = try await created(f, from: session(f, outside), name: "Here") {
            $0.rootPath = f.base.path
            $0.remoteRoot = "/srv/app"
            $0.opensOn = "this-mac"
        }
        #expect(!here.opensRemotely)
        #expect(folders(here) == ["web", "."])
        #expect(both == ["layout.panes[0].tabs[1].cwd: " + Self.resetServerTabHere, "layout.panes[1].repository: " + Self.resetServerViewHere, "opens-on: 1 Tab from gordon will open on this Mac."])

        let inside = [PaneRuntime(tabs: [remoteTab("/srv/app/web", title: "build")]), git("/opt/x", on: Self.gordon, f)]
        let (none, one) = try await created(f, from: session(f, inside), name: "None") {
            $0.rootPath = f.base.path
            $0.clearRemote = true
        }
        #expect(none.remote == nil)
        #expect(repositories(none) == [nil])
        #expect(one == ["layout.panes[1].repository: " + Self.resetServerViewHere, "opens-on: 1 Tab from gordon will open on this Mac."])
    }

    /// A Tab restored without its command finds it in a layout saved from a
    /// one-off, which holds a view of the Project's own server.
    @Test func commandsSettleInALayoutSavedFromAOneOff() async throws {
        let f = try twoServers()
        defer { f.tearDown() }
        let session = try session(f, [
            git("/srv/app/repo", on: Self.gordon, f),
            PaneRuntime(tabs: [remoteTab("/srv/app/web", on: Self.rimu, title: "build"), remoteTab("/srv/app/api")]),
        ])
        let tabs = session.tree.allPanes.flatMap(\.tabs).filter(\.isRemote)
        tabs[1].projectStartupCommand = "make"
        let (saved, _) = try await editReply(f, from: session, own: true, override: Self.rimuApp, remote: Self.srv, opensOn: .remote)
        #expect(saved.layout.panes.map(\.kind) == [.gitStatus, .terminal])
        for tab in tabs {
            tab.projectStartupCommand = nil
            tab.startupCommandRecord = .notRecorded
        }
        f.store.settleRestoredStartupCommands(of: session, from: saved)
        #expect(tabs.map(\.projectStartupCommand) == [nil, "make"])
        #expect(tabs.allSatisfy { $0.startupCommandRecord == .sure })
    }

    // MARK: - A one-off on the server the Project now opens on

    /// The Project's own Session with a one-off in `/srv/app` on gordon, whose
    /// second Tab has a startup command.
    private func oneOffSession(_ f: RemoteProjectFixture) throws -> SessionRuntime {
        try makeFolders(f, "app/repo", "repo")
        let session = try serverSession(f)
        session.tree.root.firstLeafPane.tabs[1].projectStartupCommand = "make"
        return session
    }

    /// Stores `f.project` and links `session` to it with `override`, saving
    /// nothing through the app, so an open Session keeps what it has.
    @discardableResult
    private func storeDirectly(
        _ f: RemoteProjectFixture, _ session: SessionRuntime, override: ProjectRemote?, remote: ProjectRemote?, opensOn: ProjectOpensOn
    ) throws -> Project {
        var project = f.project
        project.rootPath = f.base.path
        project.remote = remote
        project.opensOn = opensOn
        try f.store.projectStore.upsert(project)
        session.linkProject(id: project.id, symbol: nil, symbolName: nil)
        session.setProjectBase(project)
        session.remoteOverride = override
        return try #require(f.store.projectStore.project(id: project.id))
    }

    /// A second Project, which no save here may change.
    private func decoy(_ f: RemoteProjectFixture) throws -> Project {
        let project = Project(
            name: "Decoy", rootPath: f.base.path, color: .pink,
            layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(title: "keep", workingDirectory: "web", startupCommand: "make keep")]))),
            runStartupCommandsOnOpen: true, remote: Self.gordonApp, opensOn: .remote)
        try f.store.projectStore.upsert(project)
        return try #require(f.store.projectStore.project(id: project.id))
    }

    private static let movedTabs = [ProjectTab(title: "build", workingDirectory: "app/web"), ProjectTab(workingDirectory: "app/api", startupCommand: "make")]

    @Test func editFromAOneOffOnTheProjectsServerMeasuresFromTheProjectsFolder() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let other = try decoy(f)
        let session = try oneOffSession(f)
        let (saved, warnings) = try await editReply(f, from: session, own: true, override: Self.gordonApp, remote: Self.srv, opensOn: .remote)
        #expect(saved.layout.panes[0].tabs == Self.movedTabs)
        #expect(repositories(saved) == ["app/repo"])
        #expect(saved.remote == Self.srv && saved.opensOn == .remote)
        #expect(warnings.isEmpty)
        #expect(session.remoteOverride == nil)
        #expect(session.remoteHome == SessionRemoteHome(server: Self.gordon, folder: "/srv", localRoot: f.base.path))
        #expect(f.store.projectStore.project(id: other.id) == other)
    }

    @Test func updateFromAOneOffOnTheProjectsServerMeasuresFromTheProjectsFolder() throws {
        let f = try plain()
        defer { f.tearDown() }
        let other = try decoy(f)
        let session = try oneOffSession(f)
        let project = try storeDirectly(f, session, override: Self.gordonApp, remote: Self.srv, opensOn: .remote)
        let draft = SaveSessionAsProject.draft(for: session, destination: .update(project.id), store: f.store)
        #expect(draft.captureNotes.isEmpty)
        let saved = try #require(editor(f, draft).save())
        #expect(saved.layout.panes[0].tabs == Self.movedTabs)
        #expect(repositories(saved) == ["app/repo"])
        #expect(saved.remote == Self.srv && saved.opensOn == .remote)
        #expect(session.remoteOverride == nil)
        #expect(f.store.projectStore.project(id: other.id) == other)
    }

    @Test func anEditorSaveForgetsARedundantOneOff() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try oneOffSession(f)
        let project = try storeDirectly(f, session, override: Self.gordonApp, remote: Self.gordonApp, opensOn: .thisMac)
        let model = editor(f, ProjectDraft(stored: project))
        model.setRemoteRoot("/srv")
        model.setOpensOn(.remote)
        #expect(model.save() != nil)
        #expect(session.remoteOverride == nil)
        await f.store.remoteHomeFolderCheck?.value
        #expect(session.remoteHome == SessionRemoteHome(server: Self.gordon, folder: "/srv", localRoot: f.base.path))
        let (saved, warnings) = try await editAgain(f, from: session)
        #expect(saved.layout.panes[0].tabs == Self.movedTabs)
        #expect(repositories(saved) == ["app/repo"])
        #expect(warnings.isEmpty)
    }

    @Test func aRemoteOnlyEditForgetsARedundantOneOff() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try oneOffSession(f)
        let project = try storeDirectly(f, session, override: Self.gordonApp, remote: nil, opensOn: .thisMac)
        let outcome = await f.store.editProjectForXPC(ProjectWriteRequest(target: project.name, remoteServer: "gordon", remoteRoot: "/srv", opensOn: "remote"))
        guard case .success = outcome else { Issue.record("\(outcome)"); return }
        #expect(f.store.projectStore.project(id: project.id)?.layout == project.layout)
        #expect(session.remoteOverride == nil)
        #expect(session.remoteHome == SessionRemoteHome(server: Self.gordon, folder: "/srv", localRoot: f.base.path))
        let (saved, warnings) = try await editAgain(f, from: session)
        #expect(saved.layout.panes[0].tabs == Self.movedTabs)
        #expect(repositories(saved) == ["app/repo"])
        #expect(warnings.isEmpty)
    }

    @Test func aTabOutsideTheProjectsFolderIsResetWithItsNote() async throws {
        let elsewhere = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/opt/x")
        let f = try plain()
        defer { f.tearDown() }
        let session = try oneOffSession(f)
        try storeDirectly(f, session, override: Self.gordonApp, remote: elsewhere, opensOn: .remote)
        let resetView = "This view was showing a repository outside the Project's folder on the server, so it is set to that folder."
        let draft = SaveSessionAsProject.draft(for: session, destination: .update(f.project.id), store: f.store)
        #expect(folders(draft) == [".", "."])
        #expect(draft.captureNotes == [
            .tabDirectory(slot: 0, tab: 0): Self.resetServerTab, .tabDirectory(slot: 0, tab: 1): Self.resetServerTab, .repository(slot: 1): resetView,
        ])
        let (saved, warnings) = try await editAgain(f, from: session)
        #expect(saved.layout.panes[0].tabs == [ProjectTab(title: "build", workingDirectory: "."), ProjectTab(workingDirectory: ".", startupCommand: "make")])
        #expect(repositories(saved) == [nil])
        #expect(warnings == [
            "layout.panes[0].tabs[0].cwd: " + Self.resetServerTab, "layout.panes[0].tabs[1].cwd: " + Self.resetServerTab,
            "layout.panes[1].repository: " + resetView,
        ])
    }

    @Test func eachSessionIsJudgedByItsOwnOneOff() throws {
        let f = try twoServers()
        defer { f.tearDown() }
        var project = f.project
        project.rootPath = f.base.path
        project.opensOn = .thisMac
        try f.store.projectStore.upsert(project)
        var other = try decoy(f)
        other.opensOn = .thisMac
        try f.store.projectStore.upsert(other)
        let onGordon = try f.store.openProject(id: project.id, mode: .openNew, onServer: Self.gordonApp).session
        let onRimu = try f.store.openProject(id: project.id, mode: .openNew, onServer: Self.rimuApp).session
        let another = try f.store.openProject(id: other.id, mode: .openNew, onServer: Self.gordonApp).session
        let model = editor(f, ProjectDraft(stored: try #require(f.store.projectStore.project(id: project.id))))
        model.setRemoteRoot("/srv")
        model.setOpensOn(.remote)
        #expect(model.save() != nil)
        #expect(onGordon.remoteOverride == nil)
        #expect(onGordon.remoteHome?.folder == "/srv")
        #expect(onRimu.remoteOverride == Self.rimuApp)
        #expect(onRimu.remoteHome?.server == Self.rimu && onRimu.remoteHome?.folder == "/srv/app")
        #expect(another.remoteOverride == Self.gordonApp)
        #expect(another.remoteHome?.folder == "/srv/app")
    }

    @Test func aForgottenOneOffIsNotInTheLayoutFile() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let tab = TabRuntime(titleOverride: "build", remote: RemoteTabSpec(
            server: Self.gordon, request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock()))
        tab.applyReportedWorkingDirectory("/srv/app/web")
        let session = try session(f, tabs: [tab])
        try storeDirectly(f, session, override: Self.gordonApp, remote: Self.srv, opensOn: .remote)
        func file() throws -> Data { try HostLayoutSnapshot.capture(windows: f.store.windows) { _ in nil }.encoded() }
        #expect(String(decoding: try file(), as: UTF8.self).contains("remoteServerPin"))
        let (saved, _) = try await editAgain(f, from: session)
        #expect(folders(saved) == ["app/web"])
        let after = try file()
        #expect(!String(decoding: after, as: UTF8.self).contains("remoteServerPin"))
        let snapshot: HostLayoutSnapshot = try #require(HostLayoutSnapshot.decode(after))
        let relaunched = AppStateStore(
            preferences: f.defaults, projectsFileURL: f.base.appendingPathComponent("projects.json"),
            featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true),
            layoutSnapshot: snapshot,
            remoteRestoreSpec: { RemoteTabSpec(server: $0, request: $1, channel: FakeRemoteChannel(), clock: TestClock()) })
        let restored = try #require(relaunched.windows.flatMap(\.sessions).first { $0.projectID == f.project.id })
        #expect(restored.tree.allPanes.flatMap(\.tabs).map(\.isRemote) == [true])
        #expect(restored.remoteOverride == nil)
    }

    @Test func aOneOffElsewhereOrOfALocalProjectStays() async throws {
        let cases: [(name: String, override: ProjectRemote, remote: ProjectRemote?, opensOn: ProjectOpensOn, folders: [String], repositories: [String?])] = [
            ("rimu", Self.rimuApp, Self.srv, .remote, ["app/web", "api"], ["app/repo", "repo"]),
            ("no Remote", Self.gordonApp, nil, .thisMac, ["web", "."], ["repo"]),
            ("opens here", Self.gordonApp, Self.srv, .thisMac, ["web", "."], ["repo"]),
        ]
        for c in cases {
            let f = try twoServers()
            defer { f.tearDown() }
            try makeFolders(f, "web")
            let session = try twoServerSession(f)
            let (saved, _) = try await editReply(f, from: session, own: true, override: c.override, remote: c.remote, opensOn: c.opensOn)
            #expect(folders(saved) == c.folders, "\(c.name)")
            #expect(repositories(saved) == c.repositories, "\(c.name)")
            #expect(saved.remote == c.remote && saved.opensOn == c.opensOn, "\(c.name)")
            #expect(session.remoteOverride == c.override, "\(c.name)")
        }
    }

    @Test func editToThisMacWithAStaleOneOffMeasuresFromTheProjectsFolder() async throws {
        for clear in [false, true] {
            let f = try plain()
            defer { f.tearDown() }
            try makeFolders(f, "app/web", "app/api")
            let (saved, warnings) = try await editReply(f, from: oneOffSession(f), own: true, override: Self.gordonApp, remote: Self.srv, opensOn: .remote) {
                if clear { $0.clearRemote = true } else { $0.opensOn = "this-mac" }
            }
            #expect(saved.opensOn == .thisMac)
            #expect(saved.remote == (clear ? nil : Self.srv))
            #expect(saved.layout.panes[0].tabs == Self.movedTabs)
            #expect(repositories(saved) == ["app/repo"])
            #expect(warnings == ["opens-on: 2 Tabs and 1 view from gordon will open on this Mac."])
        }
    }

    // MARK: - What opens on another computer than it was on

    private static let cwd0 = "layout.panes[0].tabs[0].cwd: "
    private static let repository1 = "layout.panes[1].repository: "

    /// A Tab outside `f`'s folder, one in its `web`, and a Git Status Pane
    /// outside it, all on this Mac.
    private func localSession(_ f: RemoteProjectFixture) throws -> SessionRuntime {
        try makeFolders(f, "web", "repo")
        return try session(f, [
            PaneRuntime(tabs: [localTab("/opt/elsewhere", title: "logs"), localTab(f.base.path + "/web", title: "build")]),
            view(.gitStatus, GitStatusPaneContent(directoryPath: "/opt/elsewhere/repo")),
        ])
    }

    private func onServer(_ name: String, _ f: RemoteProjectFixture) -> (inout ProjectWriteRequest) -> Void {
        { [root = f.base.path] in
            $0.rootPath = root
            $0.remoteServer = name
            $0.remoteRoot = "/srv"
            $0.opensOn = "remote"
        }
    }

    @Test func localTabsOutsideTheRootSayWhereTheyOpen() async throws {
        let there = [Self.cwd0 + CaptureTextTests.tabTo("gordon"), Self.repository1 + CaptureTextTests.viewTo("gordon"), "opens-on: 1 Tab from this Mac will open on gordon."]
        let f = try plain()
        defer { f.tearDown() }
        let edited = try await editReply(f, from: localSession(f), remote: Self.srv, opensOn: .remote)
        #expect(edited.warnings == there)
        let made = try await created(f, from: localSession(f), onServer("gordon", f))
        #expect(made.warnings == there)
        let session = try localSession(f)
        try storeDirectly(f, session, override: nil, remote: Self.srv, opensOn: .remote)
        let model = editor(f, SaveSessionAsProject.draft(for: session, destination: .update(f.project.id), store: f.store))
        #expect(model.validate().warnings == [
            .tabDirectory(slot: 0, tab: 0): CaptureTextTests.tabTo("gordon"), .repository(slot: 1): CaptureTextTests.viewTo("gordon"),
            .opensOn: "1 Tab from this Mac will open on gordon.",
        ])

        let here = [Self.cwd0 + CaptureTextTests.tabHere, Self.repository1 + CaptureTextTests.viewHere]
        let g = try plain()
        defer { g.tearDown() }
        #expect(try await editReply(g, from: localSession(g)).warnings == here)
        #expect(try await created(g, from: localSession(g)) { $0.rootPath = g.base.path }.warnings == here)
        #expect(try await editReply(g, from: localSession(g), remote: Self.srv, opensOn: .thisMac).warnings == here)
    }

    /// The remote views flag is off, so a Project on a server has its views read this Mac.
    @Test func aViewThatReadsThisMacIsWordedForThisMac() async throws {
        let f = try RemoteProjectFixture(plainSession: true)
        defer { f.tearDown() }
        let (_, warnings) = try await editReply(f, from: localSession(f), remote: Self.srv, opensOn: .remote)
        #expect(warnings == [Self.cwd0 + CaptureTextTests.tabTo("gordon"), Self.repository1 + CaptureTextTests.viewHere, "opens-on: 1 Tab from this Mac will open on gordon."])
    }

    @Test func whatFitsAndMovesIsCountedOnce() async throws {
        let f = try twoServers()
        defer { f.tearDown() }
        try makeFolders(f, "web", "api")
        func local() throws -> SessionRuntime {
            try session(f, [
                PaneRuntime(tabs: [localTab(f.base.path + "/web", title: "build"), localTab(f.base.path + "/api")]),
                view(.gitStatus, GitStatusPaneContent(directoryPath: f.base.path + "/repo")),
                view(.systemMetrics, on: Self.cedar, SystemMetricsPaneContent(server: Self.cedar, data: f.data)),
            ])
        }
        #expect(try await editReply(f, from: local(), remote: Self.srv, opensOn: .remote).warnings
            == ["opens-on: 2 Tabs and 1 view from this Mac will open on gordon."] + Self.leftOutCedar)
        #expect(try await created(f, from: local(), onServer("rimu", f)).warnings
            == ["opens-on: 2 Tabs and 1 view from this Mac will open on rimu."] + Self.leftOutCedar)
        #expect(try await editReply(f, from: local()).warnings == Self.leftOutCedar)

        let g = try twoServers()
        defer { g.tearDown() }
        #expect(try await editReply(g, from: serverSession(g), own: true, remote: Self.gordonApp, opensOn: .remote) { $0.remoteServer = "rimu" }.warnings
            == ["opens-on: 2 Tabs and 1 view from gordon will open on rimu."])

        let h = try twoServers()
        defer { h.tearDown() }
        try makeFolders(h, "web", "api")
        #expect(try await editReply(h, from: serverSession(h), own: true, override: Self.gordonApp).warnings
            == ["opens-on: 2 Tabs and 1 view from gordon will open on this Mac."])
    }

    @Test func theLineFollowsOpenOn() throws {
        let f = try twoServers()
        defer { f.tearDown() }
        let session = try localSession(f)
        let stored = try storeDirectly(f, session, override: nil, remote: Self.srv, opensOn: .thisMac)
        let model = editor(f, SaveSessionAsProject.draft(for: session, destination: .update(stored.id), store: f.store))
        let here: [ProjectEditorField: String] = [.tabDirectory(slot: 0, tab: 0): CaptureTextTests.tabHere, .repository(slot: 1): CaptureTextTests.viewHere]
        func there(_ server: String) -> [ProjectEditorField: String] {
            [
                .tabDirectory(slot: 0, tab: 0): CaptureTextTests.tabTo(server), .repository(slot: 1): CaptureTextTests.viewTo(server),
                .opensOn: "1 Tab from this Mac will open on \(server).",
            ]
        }
        #expect(model.validate().warnings == here)
        model.setOpensOn(.remote)
        #expect(model.validate().warnings == there("gordon"))
        model.setRemoteServer(pin: "bb22")
        #expect(model.validate().warnings == there("rimu"))
        model.setRemoteRoot("/srv/other")
        #expect(model.validate().warnings == there("rimu"))
        model.setTabDirectory(0, "logs")
        #expect(model.validate().warnings[.opensOn] == "2 Tabs from this Mac will open on rimu.", "a folder typed in place of the note")
        model.setTabDirectory(0, "web")
        model.setRemoteServer(pin: nil)
        #expect(model.validate().warnings == [.repository(slot: 1): CaptureTextTests.viewHere])
        #expect(f.store.projectStore.project(id: stored.id) == stored)
    }

    @Test func aServerTabsNoteFollowsTheRemoteFolder() throws {
        let f = try twoServers()
        defer { f.tearDown() }
        try makeFolders(f, "app/web")
        let session = try session(f, [
            PaneRuntime(tabs: [remoteTab("/srv/app/web", title: "build"), remoteTab("/opt/x"), remoteTab()]),
            git("/opt/x", on: Self.gordon, f),
        ])
        let stored = try storeDirectly(f, session, override: nil, remote: Self.srv, opensOn: .remote)
        let model = editor(f, SaveSessionAsProject.draft(for: session, destination: .update(stored.id), store: f.store))
        func warnings(_ tab: String, _ view: String, line: String? = nil) -> [ProjectEditorField: String] {
            var all: [ProjectEditorField: String] = [
                .tabDirectory(slot: 0, tab: 1): tab, .tabDirectory(slot: 0, tab: 2): CaptureTextTests.tabServer, .repository(slot: 1): view,
            ]
            all[.opensOn] = line
            return all
        }
        let measured = warnings(CaptureTextTests.tabMeasured, CaptureTextTests.viewMeasured)
        let moved: [ProjectEditorField: String] = [
            .tabDirectory(slot: 0, tab: 0): CaptureTextTests.tabMeasured, .tabDirectory(slot: 0, tab: 2): CaptureTextTests.tabServer,
        ]
        #expect(model.validate().warnings == measured)
        model.setRemoteRoot("/opt")
        #expect(model.validate().warnings == moved)
        model.setRemoteRoot("/srv")
        #expect(model.validate().warnings == measured)
        model.setOpensOn(.thisMac)
        #expect(model.validate().warnings == warnings(CaptureTextTests.tabServer, CaptureTextTests.viewServer, line: "1 Tab from gordon will open on this Mac."))
        #expect(f.store.projectStore.project(id: stored.id) == stored)
    }

    /// A Tab of every origin, folder and Project: what the note and the line
    /// say together is each Tab that opens elsewhere, once.
    @Test func eachTabIsNotedOrCounted() throws {
        let f = try twoServers()
        defer { f.tearDown() }
        try makeFolders(f, "web")
        let pins: [String?] = [nil, nil, nil, "aa11", "aa11", "aa11", "bb22", "bb22"]
        let session = try session(f, tabs: [
            localTab(f.base.path + "/web"), localTab("/opt/x"), localTab(nil),
            remoteTab("/srv/app/web"), remoteTab("/opt/x"), remoteTab(),
            remoteTab("/srv/app/web", on: Self.rimu), remoteTab("/opt/x", on: Self.rimu),
        ])
        let places: [(remote: ProjectRemote?, opensOn: ProjectOpensOn)] = [
            (nil, .thisMac), (Self.srv, .thisMac), (Self.srv, .remote), (Self.gordonApp, .remote), (Self.rimuApp, .remote),
        ]
        for place in places {
            for override in [nil, Self.gordonApp, Self.rimuApp] {
                let stored = try storeDirectly(f, session, override: override, remote: place.remote, opensOn: place.opensOn)
                let model = editor(f, SaveSessionAsProject.draft(for: session, destination: .update(stored.id), store: f.store))
                for opensOn in [ProjectOpensOn.thisMac, .remote] {
                    model.setOpensOn(opensOn)
                    let destination = model.draft?.opensOn == .remote ? place.remote?.serverKeyHash : nil
                    let warnings = model.validate().warnings
                    let notes = model.draft?.captureNotes ?? [:]
                    let notNoted = pins.indices.filter { notes[.tabDirectory(slot: 0, tab: $0)] == nil }
                    #expect(notes.keys.allSatisfy { warnings[$0] != nil })
                    let counted = notNoted.filter { pins[$0] != destination }.count
                    let said = warnings[.opensOn].flatMap { Int($0.prefix { $0 != " " }) } ?? 0
                    #expect(said == counted, "\(place) \(String(describing: override)) \(opensOn): \(warnings)")
                }
            }
        }
    }

    @Test func aServerThatMayBeThisMacGivesNoLine() async throws {
        let expected: [ProjectEditorField: String] = [.tabDirectory(slot: 0, tab: 0): CaptureTextTests.tabUnsure, .repository(slot: 1): CaptureTextTests.viewUnsure]
        for name in ["this Mac", "not paired", "not loaded"] {
            let f = try RemoteProjectFixture(
                plainSession: true, remoteViews: true, servers: name == "not loaded" ? nil : [name == "not paired" ? RemoteProjectOpenTests.rimu : RemoteProjectFixture.gordon],
                localKeyHashes: { name == "this Mac" ? ["aa11"] : [] })
            defer { f.tearDown() }
            await f.directory.refreshLocalServerKeys()
            for folder in [f.base.path, "/not-here"] {
                let session = try localSession(f)
                let remote = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: folder)
                try storeDirectly(f, session, override: nil, remote: remote, opensOn: .remote)
                let model = editor(f, SaveSessionAsProject.draft(for: session, destination: .update(f.project.id), store: f.store))
                #expect(model.validate().warnings == expected, "\(name) \(folder)")
            }
        }
    }

    /// An editor on an Update draft of a Project on gordon, whose notes and
    /// line are those of `localSession(_:)`.
    private func movedEditor(_ f: RemoteProjectFixture) throws -> ProjectEditorViewModel {
        let session = try localSession(f)
        try storeDirectly(f, session, override: nil, remote: Self.srv, opensOn: .remote)
        let model = editor(f, SaveSessionAsProject.draft(for: session, destination: .update(f.project.id), store: f.store))
        #expect(model.validate().warnings[.opensOn] == "1 Tab from this Mac will open on gordon.")
        return model
    }

    @Test func structureEditsDropTheLine() throws {
        let f = try plain()
        defer { f.tearDown() }
        let edits: [(name: String, edit: (ProjectEditorViewModel) -> Void)] = [
            ("preset", { _ = $0.changePreset(to: .singlePane, confirmDrop: true) }),
            ("kind", { $0.selectSlot(1); $0.setKind(.systemMetrics) }),
            ("removed Tab", { $0.removeTab(at: 0) }),
            ("layout", { $0.applyLayout(.preset(.singlePane)) }),
        ]
        for e in edits {
            let model = try movedEditor(f)
            e.edit(model)
            #expect(model.validate().warnings.isEmpty, "\(e.name)")
        }
    }

    @Test func aNewRootKeepsTheLine() throws {
        let f = try plain()
        defer { f.tearDown() }
        let model = try movedEditor(f)
        model.setRootPath(f.base.path + "/web")
        let expected: [ProjectEditorField: String] = [
            .tabDirectory(slot: 0, tab: 0): CaptureTextTests.tabTo("gordon"), .repository(slot: 1): CaptureTextTests.viewTo("gordon"),
            .opensOn: "1 Tab from this Mac will open on gordon.",
        ]
        #expect(model.validate().warnings == expected)
        let chosen = try movedEditor(f)
        chosen.applyChosenRoot(f.base.appendingPathComponent("web"))
        #expect(chosen.validate().warnings == expected)
    }

    @Test func anAddedTabIsNotCounted() throws {
        let f = try plain()
        defer { f.tearDown() }
        let model = try movedEditor(f)
        model.addTab()
        model.setTabDirectory(2, "api")
        #expect(model.draft?.layout.panes[0].tabs.count == 3)
        #expect(model.validate().warnings[.opensOn] == "1 Tab from this Mac will open on gordon.")
    }

    /// The words change, not what is saved.
    @Test func savedLayoutsAreTheSame() async throws {
        func layout(_ tabs: [ProjectTab], repository: String?) -> ProjectLayout {
            ProjectLayout(
                root: .split(direction: .horizontal, children: [
                    .pane(ProjectPane(kind: .terminal, tabs: tabs, activeTab: 0)), .pane(ProjectPane(kind: .gitStatus, repositoryPath: repository)),
                ]),
                preset: .horizontalSplit, focusedSlot: 0, splitFractions: [[0.5, 0.5]])
        }
        let f = try twoServers()
        defer { f.tearDown() }
        let local = layout([ProjectTab(title: "logs", workingDirectory: "."), ProjectTab(title: "build", workingDirectory: "web")], repository: nil)
        #expect(try await editReply(f, from: localSession(f), remote: Self.srv, opensOn: .remote).saved.layout == local)
        #expect(try await created(f, from: localSession(f), onServer("gordon", f)).saved.layout == local)
        let server = layout([ProjectTab(title: "build", workingDirectory: "web"), ProjectTab(workingDirectory: "api")], repository: "repo")
        #expect(try await editReply(f, from: serverSession(f), own: true, remote: Self.gordonApp, opensOn: .remote) { $0.remoteServer = "rimu" }.saved.layout == server)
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

    /// The home folder only stands in for a folder nobody knows, so it is
    /// neither the root nor, as `~`, the folder on the server.
    @Test func createOnAServerFromAnUnknownFolderNeverSavesTheHomeFolder() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try session(f, [
            PaneRuntime(tabs: [localTab(nil), remoteTab("/Users/ann/dev/app")]),
            view(.gitStatus, GitStatusPaneContent(directoryPath: NSHomeDirectory() + "/dev/other")),
        ])
        for opensOn in [nil, "this-mac", "remote"] {
            let request = ProjectWriteRequest(name: "Made", layout: .fromSession(session.id), remoteServer: "gordon", opensOn: opensOn)
            guard case .failure(let message) = await f.store.createProjectForXPC(request) else { Issue.record("saved"); continue }
            #expect(message == "remote-root: Enter the folder on gordon.")
        }
        #expect(f.store.projectStore.projects.map(\.id) == [f.project.id])

        for opensOn in [nil, "remote"] {
            let (saved, _) = try await created(f, from: session, name: "Made \(opensOn ?? "here")") {
                $0.remoteServer = "gordon"
                $0.remoteRoot = "~/x"
                $0.opensOn = opensOn
            }
            #expect(saved.rootPath == "")
            #expect(saved.remote == ProjectRemote(serverKeyHash: Self.gordon.pin, serverName: "gordon", rootPath: "~/x"))
            #expect(repositories(saved) == [nil])
        }

        let local = ProjectWriteRequest(name: "Local", layout: .fromSession(session.id))
        guard case .failure(let message) = await f.store.createProjectForXPC(local) else { Issue.record("saved"); return }
        #expect(message.hasPrefix("path: Batty could not tell which folder"))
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
        #expect(draft.remote?.serverKeyHash == Self.gordon.pin && draft.remote?.rootPath == "")
        #expect(draft.rootPath == "" && !draft.rootNeedsChoosing)
        #expect(repositories(draft.makeProject()) == [nil])
    }

    @Test func createWithRemoteRootMeasuresFromIt() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let (saved, warnings) = try await created(f, from: serverSession(f)) { $0.remoteRoot = "/srv" }
        #expect(saved.remote == Self.srv && saved.opensOn == .remote)
        #expect(folders(saved) == ["app/web", "app/api"])
        #expect(repositories(saved) == ["app/repo"])
        #expect(saved.rootPath == "")
        #expect(!warnings.contains { $0.hasPrefix("layout") })

        let home = try session(f, tabs: [remoteTab("/Users/ann/dev/app/web"), remoteTab("/Users/ann/dev/app/api")])
        let (inHome, _) = try await created(f, from: home, name: "Home") { $0.remoteRoot = "~/dev" }
        #expect(folders(inHome) == ["app/web", "app/api"])
        #expect(inHome.remote?.rootPath == "~/dev")
        // This Mac may have the matching folder.
        let mirrored = NSHomeDirectory() + "/dev"
        #expect(inHome.rootPath == (FolderDisk.real.presence(mirrored) == .folder ? mirrored : ""))
    }

    @Test func createOfAMixedSessionOnAServerMeasuresFromItsFolder() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "web", "repo")
        let session = try session(f, [
            PaneRuntime(tabs: [localTab(f.base.path + "/web", title: "build"), remoteTab("/srv/app/api")]),
            view(.gitStatus, on: Self.gordon, GitStatusPaneContent(directoryPath: "/srv/app/repo", server: Self.gordon, data: f.data)),
        ])
        let (saved, warnings) = try await created(f, from: session) {
            $0.rootPath = f.base.path
            $0.remoteServer = "gordon"
            $0.remoteRoot = "/srv/app"
            $0.opensOn = "remote"
        }
        #expect(saved.rootPath == f.base.path)
        #expect(saved.remote == ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app"))
        #expect(folders(saved) == ["web", "api"])
        #expect(repositories(saved) == ["repo"])
        #expect(warnings == ["opens-on: 1 Tab from this Mac will open on gordon."])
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

    @Test func createOfAServerSessionWithPathKeepsTheServerFolders() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "site/repo")
        let (saved, warnings) = try await created(f, from: serverSession(f)) { $0.rootPath = f.base.path + "/site" }
        #expect(saved.rootPath == f.base.path + "/site")
        #expect(saved.remote == ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app"))
        #expect(folders(saved) == ["web", "api"])
        #expect(repositories(saved) == ["repo"])
        #expect(warnings.isEmpty)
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

    @Test func createWithARelativePathOrFolderSavesNothing() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let session = try serverSession(f)
        for (root, folder, field) in [("site", nil, "path:"), (nil, "srv", "remote-root:")] as [(String?, String?, String)] {
            let request = ProjectWriteRequest(name: "Made", rootPath: root, layout: .fromSession(session.id), remoteRoot: folder)
            guard case .failure(let message) = await f.store.createProjectForXPC(request) else { Issue.record("saved"); continue }
            #expect(message.hasPrefix(field), "\(message)")
        }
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

    // MARK: - A remote Tab in a Project that opens on this Mac

    private static func cwd(_ tab: Int) -> String { "layout.panes[0].tabs[\(tab)].cwd: " }

    /// `site` with `src` and `web`, each with another name in its project file.
    private func makeSite(_ f: RemoteProjectFixture) throws -> String {
        try makeFolders(f, "site/src", "site/web")
        for (folder, name) in [("site", "local-site"), ("site/src", "local-src"), ("site/web", "local-web")] {
            try Data("{\"name\": \"\(name)\"}".utf8).write(to: f.base.appendingPathComponent(folder + "/package.json"))
        }
        return f.base.path + "/site"
    }

    /// Stores `f.project` as one that opens here, with nothing at its default,
    /// and links `session` to it.
    private func storeLocalProject(_ f: RemoteProjectFixture, _ session: SessionRuntime, root: String, remote: ProjectRemote?) throws -> Project {
        var project = f.project
        project.color = .pink
        project.symbol = .hammer
        project.isShared = true
        project.runStartupCommandsOnOpen = true
        project.rootPath = root
        project.remote = remote
        project.opensOn = .thisMac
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
        var warnings = model.validate().warnings
        #expect(warnings.removeValue(forKey: .remoteServer) != nil)
        #expect(warnings == [.tabDirectory(slot: 0, tab: 2): Self.resetServerTabHere, .tabDirectory(slot: 0, tab: 3): Self.resetServerTabHere])
    }

    @Test func aServerPathIsNeverResolvedHere() throws {
        let f = try plain()
        defer { f.tearDown() }
        let site = try makeSite(f)
        let link = f.base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: site + "/web"))
        let draft = newDraft(f, try session(f, tabs: [localTab(site), remoteTab(link.path)]))
        #expect(folders(draft) == [".", "."])
        #expect(draft.captureNotes[.tabDirectory(slot: 0, tab: 1)] == Self.resetServerTabHere)
    }

    @Test func aRemoteTabWithNoReportedFolderIsNamedToo() throws {
        let f = try plain()
        defer { f.tearDown() }
        let site = try makeSite(f)
        for tab in [remoteTab(belfry: site + "/web"), remoteTab(created: site + "/web"), remoteTab()] {
            let draft = newDraft(f, try session(f, tabs: [localTab(site + "/src"), tab]))
            #expect(folders(draft) == [".", "."])
            #expect(draft.captureNotes[.tabDirectory(slot: 0, tab: 1)] == Self.resetServerTabHere)
        }
    }

    @Test func updateOfALocalProjectNamesItsRemoteTabs() throws {
        for hasRemote in [false, true] {
            let f = try plain()
            defer { f.tearDown() }
            let site = try makeSite(f)
            let session = try session(f, tabs: [localTab(site + "/src"), remoteTab(site + "/web", title: "there")])
            let remote = hasRemote ? ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: site) : nil
            let stored = try storeLocalProject(f, session, root: site, remote: remote)
            let model = editor(f, SaveSessionAsProject.draft(for: session, destination: .update(stored.id), store: f.store))
            #expect(model.validate().warnings == [.tabDirectory(slot: 0, tab: 1): Self.resetServerTabHere], "\(hasRemote)")
            var expected = stored
            let made = try #require(model.draft?.makeProject())
            expected.layout = made.layout
            expected.modifiedAt = made.modifiedAt
            #expect(made == expected, "\(hasRemote)")
            #expect(folders(made) == ["src", "."], "\(hasRemote)")
            #expect(f.store.projectStore.project(id: stored.id) == stored, "\(hasRemote)")
        }
    }

    @Test func editOfALocalProjectNamesItsRemoteTabs() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let other = try decoy(f)
        try makeFolders(f, "src", "web")
        let mixed = try session(f, tabs: [localTab(f.base.path + "/src"), remoteTab(f.base.path + "/web", title: "there"), remoteTab("/opt/secret")])
        let (saved, warnings) = try await editReply(f, from: mixed)
        #expect(folders(saved) == ["src", ".", "."])
        #expect(warnings == [Self.cwd(1) + Self.resetServerTabHere, Self.cwd(2) + Self.resetServerTabHere])
        #expect(!warnings.contains { $0.contains(f.base.path) || $0.contains("secret") })
        #expect(f.store.projectStore.project(id: other.id) == other)
    }

    /// The first edit still knows the server the Session opened on.
    @Test func aSecondEditOfAProjectMovedHereNamesItsRemoteTabs() async throws {
        let f = try plain()
        defer { f.tearDown() }
        try makeFolders(f, "web", "api")
        let there = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: f.base.path)
        let session = try session(f, tabs: [remoteTab(f.base.path + "/web", title: "build"), remoteTab(f.base.path + "/api")])
        let first = try await editReply(f, from: session, own: true, remote: there, opensOn: .remote) { $0.opensOn = "this-mac" }
        #expect(folders(first.saved) == ["web", "api"])
        #expect(first.warnings == ["opens-on: 2 Tabs from gordon will open on this Mac."])
        let second = try await editAgain(f, from: session)
        #expect(folders(second.saved) == [".", "."])
        #expect(second.warnings == [Self.cwd(0) + Self.resetServerTabHere, Self.cwd(1) + Self.resetServerTabHere])
        #expect(second.saved.remote == there && second.saved.opensOn == .thisMac)
    }

    @Test func createOfAMixedSessionNamesItsRemoteTabs() async throws {
        let f = try plain()
        defer { f.tearDown() }
        let site = try makeSite(f)
        let session = try session(f, tabs: [localTab(site), localTab(site + "/src"), remoteTab(site + "/web", title: "there")])
        let (saved, warnings) = try await created(f, from: session)
        #expect(folders(saved) == [".", "src", "."])
        #expect(saved.remote == nil && saved.opensOn == .thisMac)
        #expect(warnings.filter { !$0.hasPrefix("remote: This Session has terminals") } == [Self.cwd(2) + Self.resetServerTabHere])
        #expect(warnings.count == 2)
    }

    @Test func theRemoteTabNoteStaysTrueWhenAServerIsChosen() throws {
        let f = try plain()
        defer { f.tearDown() }
        let site = try makeSite(f)
        let model = editor(f, newDraft(f, try session(f, tabs: [localTab(site), remoteTab(site + "/web")])))
        let field = ProjectEditorField.tabDirectory(slot: 0, tab: 1)
        #expect(model.validate().warnings[field] == Self.resetServerTabHere)
        model.setRemoteServer(pin: "aa11")
        model.setRemoteRoot("/srv")
        model.setOpensOn(.remote)
        #expect(model.validate().warnings[field] == Self.resetServerTab)
        #expect(model.validate().warnings[.opensOn] == "1 Tab from this Mac will open on gordon.")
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
        let options: [(RemoteProjectFixture) -> (inout ProjectWriteRequest) -> Void] = [
            { _ in { _ in } },
            { f in { $0.rootPath = f.base.path + "/site/src" } },
            { _ in { $0.opensOn = "this-mac" } },
        ]
        for option in options {
            let f = try plain()
            defer { f.tearDown() }
            let session = try session(f, tabs: [remoteTab(try makeSite(f))])
            session.title = "Session 1"
            #expect(try await created(f, from: session, name: nil, option(f)).saved.name == "site")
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
            store: f.store.projectStore, backgrounds: f.store.projectBackgrounds, featureFlags: f.store.featureFlags,
            remoteServers: { f.directory.servers }, remoteGateOpen: { f.store.remoteTerminalsEnabled },
            viewsReadServers: { f.store.projectViewsReadServers }, isAnotherServer: { f.store.isAnotherServer(pin: $0) })
        ProjectEditorWindowController.connectSaves(of: model, to: f.store)
        model.requestNavigation(.newDraft(draft))
        return model
    }
}
