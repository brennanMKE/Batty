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

    private func plain() throws -> RemoteProjectFixture { try RemoteProjectFixture(plainSession: true) }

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
        #expect(SessionTerminalHome.commonFolder(of: ["/srv/app", "/opt/app"], home: nil) == "/")
        #expect(SessionTerminalHome.commonFolder(of: ["~/a", "~/b"], home: nil) == "~")
        #expect(SessionTerminalHome.commonFolder(of: [], home: "/Users/ann") == nil)
    }

    @Test func unknownFolderLeavesRemoteFolderEmptyAndBlocksSave() throws {
        let f = try plain()
        defer { f.tearDown() }
        let model = editor(f, newDraft(f, try session(f, tabs: [remoteTab(title: "one"), remoteTab()])))
        #expect(model.draft?.remote?.rootPath == "")
        #expect(model.draft?.opensOn == .remote)
        #expect(model.draft?.rootPath == NSHomeDirectory())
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

    @Test func missingLocalRootWarnsButSaves() throws {
        let f = try plain()
        defer { f.tearDown() }
        let missing = f.base.path + "/not-here"
        let model = editor(f, newDraft(f, try session(f, tabs: [remoteTab(missing)])))
        #expect(model.validate().errors.isEmpty)
        #expect(model.validate().warnings[.root]?.hasPrefix("This folder isn't on this Mac.") == true)
        #expect(model.save()?.rootPath == missing)
        #expect(!FileManager.default.fileExists(atPath: missing))
    }

    @Test func switchingToThisMacRequiresTheFolder() throws {
        let f = try plain()
        defer { f.tearDown() }
        let model = editor(f, newDraft(f, try session(f, tabs: [remoteTab(f.base.path + "/not-here")])))
        #expect(model.canSave)
        model.setOpensOn(.thisMac)
        #expect(model.validate().errors[.root] == "This folder does not exist.")
        #expect(!model.canSave)
    }

    // MARK: - Update Project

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
        let session = try session(f, tabs: [remoteTab("/srv/one-off")])
        session.linkProject(id: f.project.id, symbol: nil, symbolName: nil)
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

    private func editor(_ f: RemoteProjectFixture, _ draft: ProjectDraft) -> ProjectEditorViewModel {
        let model = ProjectEditorViewModel(
            store: f.store.projectStore, backgrounds: f.store.projectBackgrounds, featureFlags: f.store.featureFlags,
            remoteServers: { f.directory.servers }, remoteGateOpen: { f.store.remoteTerminalsEnabled })
        ProjectEditorWindowController.connectSaves(of: model, to: f.store)
        model.requestNavigation(.newDraft(draft))
        return model
    }
}
