// OneOffFolderSweepTests.swift

import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit

/// Every way a Project can change under a Session with a one-off Open on
/// Server, then every way to save that Session. The expected result is where
/// each Tab opens, not the rule that picks the folder.
@MainActor
struct OneOffFolderSweepTests {
    private static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    private static let rimu = RemoteServerRef(pin: "bb22", name: "rimu")

    private static func folder(_ path: String, on server: RemoteServerRef) -> ProjectRemote {
        ProjectRemote(serverKeyHash: server.pin, serverName: server.name, rootPath: path)
    }

    private enum Change: CaseIterable { case stored, editor, edit, synced }
    private enum Save: CaseIterable { case update, edit }

    /// A Tab or Git Status Pane on `server` in `folder`.
    private struct Place {
        let server: RemoteServerRef
        let folder: String
    }

    /// `web` is both `/srv/app/web` from the one-off's folder and `/srv/web`
    /// from the Project's, so a wrong folder finds another Tab's place.
    private static let places = [
        Place(server: gordon, folder: "/srv/app/web"), Place(server: gordon, folder: "/srv/web"), Place(server: gordon, folder: "/srv/app"),
        Place(server: gordon, folder: "/opt/x/web"), Place(server: rimu, folder: "/srv/app/web"), Place(server: rimu, folder: "/srv/api"),
    ]
    private static let views = [Place(server: gordon, folder: "/srv/app/repo"), Place(server: rimu, folder: "/srv/app/repo")]

    private struct World {
        let f: RemoteProjectFixture
        let session: SessionRuntime
        let tabs: [TabRuntime]
        let views: [PaneRuntime]
        let base: Project
        let decoy: Project
        var store: AppStateStore { f.store }

        @MainActor func current() throws -> Project { try #require(store.projectStore.project(id: base.id)) }
    }

    private func command(_ index: Int) -> String { "make \(index)" }

    private func world() throws -> World {
        let f = try RemoteProjectFixture(plainSession: true, servers: [RemoteProjectFixture.gordon, RemoteProjectOpenTests.rimu])
        let tabs = Self.places.enumerated().map { index, place in
            let tab = TabRuntime(titleOverride: "tab \(index)", remote: RemoteTabSpec(
                server: place.server, request: .create(workingDirectory: nil, command: nil, labels: [:], tags: []), channel: FakeRemoteChannel(), clock: TestClock()))
            tab.applyReportedWorkingDirectory(place.folder)
            return tab
        }
        let views = Self.views.map { view in
            PaneRuntime(kind: .gitStatus, source: .server(view.server), isSessionSelected: false, contentFactory: { _ in
                GitStatusPaneContent(directoryPath: view.folder, server: view.server, data: f.data)
            })
        }
        let session = try #require(f.store.windows.first?.sessions.first)
        let nodes = ([PaneRuntime(tabs: tabs)] + views).map(SplitTreeNode.leaf)
        session.tree.root = nodes.dropFirst().reduce(nodes[0]) {
            .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: $0, right: $1)
        }
        session.tree.focusedPaneID = session.tree.root.firstLeafPane.id
        var base = f.project
        base.rootPath = f.base.path
        base.remote = nil
        base.opensOn = .thisMac
        base.color = .pink
        base.notificationsMuted = session.notificationsMuted
        base.paneListExpanded = session.isPaneListExpanded
        let decoy = Project(
            name: "Decoy", rootPath: f.base.path, color: .pink,
            layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(title: "keep", workingDirectory: "web", startupCommand: "make keep")]))),
            runStartupCommandsOnOpen: true, remote: Self.folder("/srv/app", on: Self.gordon), opensOn: .remote)
        try f.store.projectStore.upsert(decoy)
        return World(f: f, session: session, tabs: tabs, views: views, base: base, decoy: try #require(f.store.projectStore.project(id: decoy.id)))
    }

    private func editor(_ w: World, _ draft: ProjectDraft) -> ProjectEditorViewModel {
        let model = ProjectEditorViewModel(
            store: w.store.projectStore, backgrounds: w.store.projectBackgrounds, featureFlags: w.store.featureFlags,
            remoteServers: { w.f.directory.servers }, remoteGateOpen: { w.store.remoteTerminalsEnabled })
        ProjectEditorWindowController.connectSaves(of: model, to: w.store)
        model.requestNavigation(.newDraft(draft))
        return model
    }

    private func reset(_ w: World, oneOff: ProjectRemote?) throws {
        try w.store.projectStore.upsert(w.base)
        w.session.linkProject(id: w.base.id, symbol: w.base.symbol, symbolName: w.base.customSymbolName)
        w.session.setProjectBase(w.base)
        w.session.title = w.base.name
        w.session.colorIndex = w.base.color.rawValue
        w.session.remoteOverride = oneOff
        for (index, tab) in w.tabs.enumerated() {
            tab.projectStartupCommand = command(index)
            tab.startupCommandRecord = .sure
            tab.projectBackgroundSeed = nil
        }
    }

    private func change(_ w: World, to remote: ProjectRemote?, opensOn: ProjectOpensOn, by change: Change) async throws {
        let before = try w.current()
        var after = before
        after.remote = remote
        after.opensOn = opensOn
        switch change {
        case .stored:
            try w.store.projectStore.upsert(after)
        case .synced:
            try w.store.projectStore.upsert(after)
            w.store.applyRemoteProjectChanges([ProjectRemoteChange(previous: before, merged: after)], isDark: true)
        case .editor:
            let model = editor(w, ProjectDraft(stored: before))
            if let remote {
                model.setRemoteServer(pin: remote.serverKeyHash)
                model.setRemoteRoot(remote.rootPath)
                model.setOpensOn(opensOn)
            }
            #expect(model.save() != nil)
        case .edit:
            let request = ProjectWriteRequest(
                target: w.base.name, remoteServer: remote?.serverName, clearRemote: remote == nil ? true : nil,
                remoteRoot: remote?.rootPath, opensOn: remote == nil ? nil : (opensOn == .remote ? "remote" : "this-mac"))
            guard case .success = await w.store.editProjectForXPC(request) else { throw SaveFailed() }
        }
        let now = try w.current()
        #expect(now.remote == remote && now.opensOn == opensOn && now.layout == before.layout)
    }

    private struct SaveFailed: Error {}

    /// Saves the Session and returns the places a note names.
    private func save(_ w: World, by save: Save) async throws -> Set<String> {
        switch save {
        case .update:
            let draft = SaveSessionAsProject.draft(for: w.session, destination: .update(w.base.id), store: w.store)
            guard editor(w, draft).save() != nil else { throw SaveFailed() }
            return Set(draft.captureNotes.keys.map(\.cliPath))
        case .edit:
            guard case .success(let reply) = await w.store.editProjectForXPC(ProjectWriteRequest(target: w.base.name, layout: .fromSession(w.session.id))) else { throw SaveFailed() }
            return Set(reply.warnings.compactMap { warning in
                guard let colon = warning.firstIndex(of: ":"), warning[colon...].hasPrefix(": This "), warning.contains(" was ") else { return nil }
                return String(warning[..<colon])
            })
        }
    }

    /// Whether a thing at `place`, saved as `relative`, is right: it opens
    /// where it was, or it is reset with a note because it lies outside.
    private func isRight(_ relative: String, _ place: Place, noted: Bool, project: Project, oneOff: ProjectRemote?) -> Bool {
        let opened: ProjectRemote? = if project.opensRemotely, project.remote?.serverKeyHash == place.server.pin {
            project.remote
        } else if oneOff?.serverKeyHash == place.server.pin {
            oneOff
        } else {
            nil
        }
        guard let opened else { return relative == "." && noted }
        let isInside = place.folder == opened.rootPath || place.folder.hasPrefix(opened.rootPath + "/")
        return isInside ? !noted && opened.directory(relative) == place.folder : noted && relative == "."
    }

    @Test func everySaveOpensTabsWhereTheyWere() async throws {
        let w = try world()
        defer { w.f.tearDown() }
        let oneOffs = [nil, Self.folder("/srv/app", on: Self.gordon), Self.folder("/srv/app", on: Self.rimu)]
        let targets: [(remote: ProjectRemote?, opensOn: ProjectOpensOn)] = [
            (nil, .thisMac), (Self.folder("/srv", on: Self.gordon), .thisMac),
            (Self.folder("/srv", on: Self.gordon), .remote), (Self.folder("/srv/app/web", on: Self.gordon), .remote),
            (Self.folder("/opt/x", on: Self.gordon), .remote), (Self.folder("/srv", on: Self.rimu), .remote),
        ]
        var cases = 0
        for oneOff in oneOffs {
            for target in targets {
                for how in Change.allCases {
                    for save in Save.allCases {
                        cases += 1
                        let name: Comment = "one-off \(oneOff?.serverName ?? "none"), Project \(target.remote?.serverName ?? "none") \(target.remote?.rootPath ?? "") \(target.opensOn), \(how), \(save)"
                        try reset(w, oneOff: oneOff)
                        try await change(w, to: target.remote, opensOn: target.opensOn, by: how)
                        let isRedundant = target.opensOn == .remote && target.remote?.serverKeyHash == oneOff?.serverKeyHash
                        #expect(w.session.remoteOverride == (isRedundant && how != .stored ? nil : oneOff), name)

                        let before = try w.current()
                        let notes = try await self.save(w, by: save)
                        let saved = try w.current()
                        #expect(w.session.remoteOverride == (isRedundant ? nil : oneOff), name)

                        let tabs = saved.layout.panes[0].tabs
                        #expect(tabs.map(\.title) == w.tabs.map(\.titleOverride), name)
                        #expect(tabs.map(\.startupCommand) == w.tabs.indices.map(command), name)
                        for (index, place) in Self.places.enumerated() {
                            let noted = notes.contains(ProjectEditorField.tabDirectory(slot: 0, tab: index).cliPath)
                            #expect(isRight(tabs[index].workingDirectory, place, noted: noted, project: before, oneOff: oneOff), "\(name) tab \(index): \(tabs[index].workingDirectory)")
                        }
                        let kept = Self.views.filter { $0.server.pin == oneOff?.serverKeyHash || (before.opensRemotely && $0.server.pin == before.remote?.serverKeyHash) }
                        let git = saved.layout.panes.dropFirst()
                        #expect(git.count == kept.count && git.allSatisfy { $0.kind == .gitStatus }, name)
                        for (slot, (pane, place)) in zip(git, kept).enumerated() {
                            let noted = notes.contains(ProjectEditorField.repository(slot: slot + 1).cliPath)
                            #expect(isRight(pane.repositoryPath ?? ".", place, noted: noted, project: before, oneOff: oneOff), "\(name) view \(slot)")
                        }

                        var unchanged = saved
                        unchanged.layout = before.layout
                        unchanged.modifiedAt = before.modifiedAt
                        #expect(unchanged == before, name)
                        #expect(w.store.projectStore.project(id: w.decoy.id) == w.decoy, name)

                        for hasPlaces in [true, false] {
                            for tab in w.tabs {
                                tab.projectStartupCommand = nil
                                tab.startupCommandRecord = .notRecorded
                                if !hasPlaces { tab.projectBackgroundSeed = nil }
                            }
                            w.store.settleRestoredStartupCommands(of: w.session, from: saved)
                            for (index, tab) in w.tabs.enumerated() {
                                #expect(tab.projectStartupCommand == nil || tab.projectStartupCommand == command(index), name)
                            }
                        }
                    }
                }
            }
        }
        #expect(cases == 144)
    }
}
