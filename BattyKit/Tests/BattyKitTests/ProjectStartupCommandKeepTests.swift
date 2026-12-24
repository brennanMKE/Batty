// ProjectStartupCommandKeepTests.swift

import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

/// A Project's saved startup commands survive every way of saving it from an
/// open Session, and never reach another Tab.
@MainActor
struct ProjectStartupCommandKeepTests {
    // MARK: - Local world

    private func layout(_ tabs: [ProjectTab]) -> ProjectLayout {
        var layout = ProjectLayout.preset(.singlePane)
        layout.root = .pane(.terminal(tabs: tabs))
        return layout
    }

    private var twoTabs: [ProjectTab] {
        [ProjectTab(title: "one", startupCommand: "echo one"), ProjectTab(title: "two", startupCommand: "echo two")]
    }

    private func opened(_ f: ProjectBackgroundFixture, _ tabs: [ProjectTab]) throws -> (AppStateStore, Project, SessionRuntime) {
        try opened(f, layout(tabs))
    }

    private func opened(_ f: ProjectBackgroundFixture, _ layout: ProjectLayout) throws -> (AppStateStore, Project, SessionRuntime) {
        let store = f.appStore()
        let project = f.project(name: "Keep", background: nil, layout: layout)
        try store.projectStore.upsert(project)
        let session = try store.openProject(id: project.id, mode: .openNew, contentFactory: noContent).session
        return (store, try #require(store.projectStore.project(id: project.id)), session)
    }

    private func snapshot(of store: AppStateStore) throws -> HostLayoutSnapshot {
        try #require(HostLayoutSnapshot.decode(try HostLayoutSnapshot.capture(windows: store.windows) { _ in nil }.encoded()))
    }

    /// The snapshot with every Tab's `startup` value replaced, or removed as
    /// in a file from before the key existed.
    private func snapshot(_ snapshot: HostLayoutSnapshot, startup: Any?) throws -> HostLayoutSnapshot {
        func rewrite(_ value: Any) -> Any {
            if let list = value as? [Any] { return list.map(rewrite) }
            guard var object = value as? [String: Any] else { return value }
            if object["startup"] != nil { object["startup"] = startup }
            return object.mapValues(rewrite)
        }
        let json = rewrite(try JSONSerialization.jsonObject(with: snapshot.encoded()))
        return try #require(HostLayoutSnapshot.decode(try JSONSerialization.data(withJSONObject: json)))
    }

    private func relaunch(_ f: ProjectBackgroundFixture, _ snapshot: HostLayoutSnapshot) throws -> (AppStateStore, SessionRuntime) {
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero),
            localFolders: .unhurried(),
            preferences: f.testDefaults.defaults,
            projectsFileURL: f.projectsFile,
            backgroundGate: .acceptingEveryImage(defaults: f.testDefaults.defaults),
            layoutSnapshot: snapshot)
        store.projectBackgrounds = f.library
        return (store, try #require(store.windows.flatMap(\.sessions).first { $0.projectID != nil }))
    }

    private func editor(_ store: AppStateStore, selecting id: UUID? = nil) -> ProjectEditorViewModel {
        let model = ProjectEditorViewModel(store: store.projectStore, initialSelection: id, folders: .allPresent(), backgrounds: store.projectBackgrounds)
        ProjectEditorWindowController.connectSaves(of: model, to: store)
        return model
    }

    private func updateDraft(_ store: AppStateStore, _ session: SessionRuntime) throws -> ProjectEditorViewModel {
        let model = editor(store)
        model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .update(try #require(session.projectID)), store: store)))
        return model
    }

    @discardableResult
    private func update(_ store: AppStateStore, _ session: SessionRuntime) throws -> Project {
        try #require(try updateDraft(store, session).save())
    }

    private func commands(_ project: Project?) -> [String?] {
        project?.layout.panes.flatMap(\.tabs).map(\.startupCommand) ?? []
    }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.flatMap(\.tabs) }

    private func swapTabs(_ session: SessionRuntime) throws {
        try #require(session.tree.allPanes.first).tabs.swapAt(0, 1)
    }

    /// A change saved on another Mac.
    private func sync(_ store: AppStateStore, _ project: Project, _ tabs: [ProjectTab]) throws -> Project {
        var merged = project
        merged.layout = layout(tabs)
        try store.projectStore.upsert(merged)
        store.applyRemoteProjectChanges([ProjectRemoteChange(previous: project, merged: merged)], isDark: true)
        return merged
    }

    // MARK: - Reproductions

    @Test func updateAfterARelaunchKeepsLocalTabCommands() throws {
        let f = try ProjectBackgroundFixture()
        let (first, _, _) = try opened(f, twoTabs)
        let (store, session) = try relaunch(f, snapshot(of: first))
        #expect(commands(try update(store, session)) == ["echo one", "echo two"])
    }

    @Test func updateAfterARelaunchKeepsRemoteTabCommands() throws {
        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.testDefaults.tearDown(); try? FileManager.default.removeItem(at: f.base) }
        var terminals = 0
        f.store.remoteTabSpecFactory = { server, _ in
            terminals += 1
            return RemoteTabSpec(server: server, request: .attach(terminalID: "t\(terminals)", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())
        }
        _ = try f.open()
        let store = AppStateStore(
            preferences: f.defaults, projectsFileURL: f.base.appendingPathComponent("projects.json"),
            featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true),
            layoutSnapshot: try snapshot(of: f.store),
            remoteRestoreSpec: { RemoteTabSpec(server: $0, request: $1, channel: FakeRemoteChannel(), clock: TestClock()) })
        let session = try #require(store.windows.flatMap(\.sessions).first { $0.projectID == f.project.id })
        let restored = tabs(session).filter(\.isRemote)
        #expect(restored.count == 3)
        #expect(commands(try update(store, session)) == ["make", nil, nil])
    }

    @Test func editFromSessionAfterARelaunchKeepsCommands() async throws {
        let f = try ProjectBackgroundFixture()
        let (first, project, _) = try opened(f, twoTabs)
        let (store, session) = try relaunch(f, snapshot(of: first))
        guard case .success(let reply) = await store.editProjectForXPC(ProjectWriteRequest(target: project.name, layout: .fromSession(session.id))) else {
            Issue.record("refused"); return
        }
        #expect(!reply.warnings.contains { $0.hasPrefix("startup-commands") })
        #expect(commands(store.projectStore.project(id: project.id)) == ["echo one", "echo two"])
    }

    @Test func commandEditedAndAddedInTheEditorSurvivesUpdateFromTheOpenSession() throws {
        let f = try ProjectBackgroundFixture()
        let (store, project, session) = try opened(f, [ProjectTab(title: "one", startupCommand: "old"), ProjectTab(title: "two")])
        let model = editor(store, selecting: project.id)
        model.setTabCommand(0, "new")
        model.setTabCommand(1, "added")
        #expect(model.save() != nil)
        #expect(commands(try update(store, session)) == ["new", "added"])
    }

    @Test func commandTypedDuringSaveAsProjectSurvivesTheNextUpdate() throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let model = editor(store)
        model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .newProject, store: store)))
        model.setTabCommand(0, "npm start")
        #expect(model.save() != nil)
        #expect(commands(try update(store, session)) == ["npm start"])
    }

    @Test func commandTypedDuringUpdateSurvivesTheNextUpdate() throws {
        let f = try ProjectBackgroundFixture()
        let (store, _, session) = try opened(f, [ProjectTab(title: "one"), ProjectTab(title: "two")])
        let model = try updateDraft(store, session)
        model.setTabCommand(1, "npm start")
        #expect(model.save() != nil)
        #expect(commands(try update(store, session)) == [nil, "npm start"])
    }

    /// #1032.
    @Test func reorderingUpdatesKeepEachTabsOwnBackground() throws {
        let f = try ProjectBackgroundFixture()
        func background(_ opacity: Double) -> TerminalBackgroundSettings {
            TerminalBackgroundSettings(imagePath: nil, fit: .contain, position: .topRight, imageOpacity: 0.35, terminalOpacity: opacity, opacityAffectsCells: true)
        }
        let (store, _, session) = try opened(f, [ProjectTab(title: "A", background: background(0.3)), ProjectTab(title: "B", background: background(0.7))])
        let (a, b) = (tabs(session)[0], tabs(session)[1])
        try swapTabs(session)
        for _ in 0..<2 {
            let saved = try update(store, session)
            #expect(saved.layout.panes[0].tabs.map(\.title) == ["B", "A"])
            #expect(saved.layout.panes[0].tabs.map(\.background) == [background(0.7), background(0.3)])
            #expect(a.backgroundOverride == background(0.3))
            #expect(b.backgroundOverride == background(0.7))
        }
        // A later Editor edit reaches the right Tab.
        let id = try #require(session.projectID)
        let model = editor(store, selecting: id)
        var project = try #require(store.projectStore.project(id: id))
        let previous = project
        project.layout = layout([ProjectTab(title: "B", background: background(0.5)), ProjectTab(title: "A", background: background(0.3))])
        try store.projectStore.upsert(project)
        model.projectSaved(previous, project)
        #expect(b.backgroundOverride == background(0.5))
        #expect(a.backgroundOverride == background(0.3))
    }

    /// #1032: the count is unchanged, but the places aren't.
    @Test func closingATabAndAddingAnotherKeepsTheOtherTabsBackground() throws {
        let f = try ProjectBackgroundFixture()
        let own = secondBackgroundValue(path: nil)
        let (store, _, session) = try opened(f, [ProjectTab(title: "A"), ProjectTab(title: "B", background: own)])
        let pane = try #require(session.tree.allPanes.first)
        let b = pane.tabs[1]
        pane.removeTab(id: pane.tabs[0].id)
        pane.tabs.append(TabRuntime(hostBridgeFactory: .disabled))
        for _ in 0..<2 {
            #expect(try update(store, session).layout.panes[0].tabs.map(\.background) == [own, nil])
            #expect(b.backgroundOverride == own)
        }
    }

    // MARK: - Moves and clearing

    @Test func tabsReorderedBeforeTheRelaunchKeepTheirOwnCommands() throws {
        let f = try ProjectBackgroundFixture()
        let (first, _, before) = try opened(f, twoTabs)
        try swapTabs(before)
        let (store, session) = try relaunch(f, snapshot(of: first))
        let saved = try update(store, session)
        #expect(saved.layout.panes[0].tabs.map(\.title) == ["two", "one"])
        #expect(commands(saved) == ["echo two", "echo one"])
    }

    @Test func tabsMovedAfterTheRelaunchKeepTheirOwnCommands() throws {
        let f = try ProjectBackgroundFixture()
        let (first, _, _) = try opened(f, twoTabs)
        let (store, session) = try relaunch(f, snapshot(of: first))
        try swapTabs(session)
        #expect(commands(try update(store, session)) == ["echo two", "echo one"])
    }

    @Test func aTabWithNoCommandStaysWithoutOneAfterARelaunch() throws {
        let f = try ProjectBackgroundFixture()
        let (first, _, _) = try opened(f, [ProjectTab(title: "one", startupCommand: "echo one"), ProjectTab(title: "two")])
        let (store, session) = try relaunch(f, snapshot(of: first))
        #expect(tabs(session).allSatisfy { $0.startupCommandRecord == .sure })
        #expect(commands(try update(store, session)) == ["echo one", nil])
    }

    @Test func aCommandClearedInTheEditorStaysClearedAtTheNextUpdate() throws {
        let f = try ProjectBackgroundFixture()
        // Equal commands, so the cleared one still appears in the Project.
        let (store, project, session) = try opened(f, [ProjectTab(title: "one", startupCommand: "same"), ProjectTab(title: "two", startupCommand: "same")])
        let model = editor(store, selecting: project.id)
        model.setTabCommand(0, "")
        #expect(model.validate().warnings[.startupCommands] == nil)
        #expect(model.save() != nil)
        let next = try updateDraft(store, session)
        #expect(next.validate().warnings[.startupCommands] == nil)
        // Cleared again, during an Update this time: no warning either.
        next.setTabCommand(1, "")
        #expect(next.validate().warnings[.startupCommands] == nil)
        #expect(commands(next.save()) == [nil, nil])
        #expect(commands(try update(store, session)) == [nil, nil])
    }

    // MARK: - Older and damaged files

    @Test func anOldSnapshotTakesCommandsFromTheSavedProject() throws {
        let f = try ProjectBackgroundFixture()
        let (first, _, _) = try opened(f, twoTabs)
        let old = try snapshot(snapshot(of: first), startup: nil)
        #expect(old.windows.flatMap { $0.sessions.flatMap { $0.layout.panes.flatMap(\.tabs) } }.allSatisfy { $0.startup == nil })
        let (store, session) = try relaunch(f, old)
        #expect(commands(try update(store, session)) == ["echo one", "echo two"])
    }

    @Test func anOldSnapshotWithMovedTabsAttachesNothingAndWarns() throws {
        let f = try ProjectBackgroundFixture()
        let (first, project, before) = try opened(f, twoTabs)
        try swapTabs(before)
        let (store, session) = try relaunch(f, snapshot(snapshot(of: first), startup: nil))
        #expect(tabs(session).allSatisfy { $0.projectStartupCommand == nil && $0.startupCommandRecord == .notRecorded })
        let warning = try #require(try updateDraft(store, session).validate().warnings[.startupCommands])
        #expect(warning.contains("echo one") && warning.contains("echo two"))
        #expect(commands(store.projectStore.project(id: project.id)) == ["echo one", "echo two"])
    }

    @Test func anOldSnapshotWithARenamedTabAttachesNothing() throws {
        let f = try ProjectBackgroundFixture()
        let (first, _, before) = try opened(f, twoTabs)
        tabs(before)[0].titleOverride = "renamed"
        let (_, session) = try relaunch(f, snapshot(snapshot(of: first), startup: nil))
        #expect(tabs(session).map(\.projectStartupCommand) == [nil, "echo two"])
    }

    /// Untitled Tabs whose folders show the saved ones were reordered.
    @Test func anOldSnapshotDoesNotTakeACommandFromATabWithAnotherFolder() throws {
        let f = try ProjectBackgroundFixture()
        for name in ["api", "web"] { try FileManager.default.createDirectory(at: f.root.appendingPathComponent(name), withIntermediateDirectories: true) }
        let api = ProjectTab(workingDirectory: "api", startupCommand: "run api")
        let web = ProjectTab(workingDirectory: "web", startupCommand: "run web")
        let (first, project, _) = try opened(f, [api, web])
        let old = try snapshot(snapshot(of: first), startup: nil)
        var changed = project
        changed.layout = layout([web, api])
        try first.projectStore.upsert(changed)
        let (_, session) = try relaunch(f, old)
        #expect(tabs(session).allSatisfy { $0.projectStartupCommand == nil })
    }

    @Test func anUnreadableStartupObjectKeepsTheTabAndIsUnsure() throws {
        let f = try ProjectBackgroundFixture()
        let (first, _, _) = try opened(f, twoTabs)
        let (_, session) = try relaunch(f, snapshot(snapshot(of: first), startup: "nonsense"))
        #expect(tabs(session).count == 2)
        #expect(tabs(session).allSatisfy { $0.projectStartupCommand == nil && $0.startupCommandRecord == .unsure })
    }

    @Test func aPlainSessionsFileHasNoStartupKey() throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore(sessions: [f.session()])
        let json = String(decoding: try HostLayoutSnapshot.capture(windows: store.windows) { _ in nil }.encoded(), as: UTF8.self)
        #expect(!json.contains("startup"))
    }

    /// A synced reorder of untitled Tabs, then a relaunch: the remembered place
    /// now names another Tab, so it must not be used.
    @Test func unsureSurvivesASecondRelaunch() throws {
        let f = try ProjectBackgroundFixture()
        let a = ProjectTab(startupCommand: "a"), b = ProjectTab(startupCommand: "b")
        let (first, project, _) = try opened(f, [a, b])
        _ = try sync(first, project, [b, a])
        let (second, _) = try relaunch(f, snapshot(of: first))
        let (_, session) = try relaunch(f, snapshot(of: second))
        #expect(tabs(session).map(\.projectStartupCommand) == ["a", "b"])
        #expect(tabs(session).allSatisfy { $0.startupCommandRecord == .unsure })
    }

    @Test func aProjectEditedWhileBattyWasClosedReachesTheRestoredTab() throws {
        let f = try ProjectBackgroundFixture()
        let (first, project, _) = try opened(f, twoTabs)
        let file = try snapshot(of: first)
        var changed = project
        changed.layout = layout([ProjectTab(title: "one", startupCommand: "changed"), twoTabs[1]])
        try first.projectStore.upsert(changed)
        let (store, session) = try relaunch(f, file)
        #expect(commands(try update(store, session)) == ["changed", "echo two"])
    }

    // MARK: - Editor saves, other Sessions and sync

    @Test func editorSaveAfterAReorderingUpdateReachesTheRightTab() throws {
        let f = try ProjectBackgroundFixture()
        let (store, project, session) = try opened(f, twoTabs)
        let one = tabs(session)[0]
        try swapTabs(session)
        try update(store, session)
        let model = editor(store, selecting: project.id)
        model.setTabCommand(1, "changed")
        #expect(model.save() != nil)
        #expect(one.projectStartupCommand == "changed")
        #expect(commands(try update(store, session)) == ["echo two", "changed"])
    }

    @Test func aSyncedCommandChangeReachesTheOpenSession() throws {
        let f = try ProjectBackgroundFixture()
        let (store, project, session) = try opened(f, twoTabs)
        _ = try sync(store, project, [twoTabs[0], ProjectTab(title: "two", startupCommand: "changed")])
        #expect(commands(try update(store, session)) == ["echo one", "changed"])
    }

    @Test(arguments: [true, false])
    func aSyncedReorderNeverPutsACommandOnAnotherTab(titled: Bool) throws {
        let f = try ProjectBackgroundFixture()
        let start = titled ? twoTabs : [ProjectTab(startupCommand: "echo one"), ProjectTab(startupCommand: "echo two")]
        let (store, project, session) = try opened(f, start)
        let merged = try sync(store, project, Array(start.reversed()))
        #expect(tabs(session).map(\.projectStartupCommand) == ["echo one", "echo two"])
        // A later in-place edit must not follow the stale place either.
        _ = try sync(store, merged, [start[1], ProjectTab(title: start[0].title, startupCommand: "changed")])
        #expect(tabs(session).map(\.projectStartupCommand) == ["echo one", "echo two"])
    }

    /// The next Update keeps what was typed, since the Session changed nothing.
    @Test func removingAndAddingATabInTheEditorMarksTabsUnsure() throws {
        let f = try ProjectBackgroundFixture()
        let (store, _, session) = try opened(f, twoTabs)
        let model = try updateDraft(store, session)
        model.removeTab(at: 0)
        model.addTab()
        model.setTabCommand(1, "added")
        #expect(model.save() != nil)
        #expect(tabs(session).map(\.projectStartupCommand) == ["echo one", "echo two"])
        #expect(tabs(session).allSatisfy { $0.startupCommandRecord == .unsure })
        let next = try updateDraft(store, session)
        #expect(next.validate().warnings[.startupCommands] == nil)
        #expect(commands(next.save()) == ["echo two", "added"])
    }

    // MARK: - Commands cleared or changed while a Tab is unsure

    private enum Clearing: CaseIterable { case withAnAddedTab, afterAnAddedTab, whileNamingAnUntitledTab }

    /// A Project with approved commands whose open Session has unsure Tabs,
    /// after the Project Editor cleared one command.
    private func cleared(_ f: ProjectBackgroundFixture, _ clearing: Clearing) throws -> (AppStateStore, Project, SessionRuntime, expected: [String?]) {
        let untitled = clearing == .whileNamingAnUntitledTab
        let start = untitled ? twoTabs.map { ProjectTab(startupCommand: $0.startupCommand) } : twoTabs
        let (store, project, session) = try opened(f, start)
        try approve(project, in: store)
        let model = editor(store, selecting: project.id)
        switch clearing {
        case .withAnAddedTab:
            model.addTab()
            model.setTabCommand(1, "")
        case .afterAnAddedTab:
            model.addTab()
            #expect(model.save() != nil)
            model.setTabCommand(1, "")
        case .whileNamingAnUntitledTab:
            model.setTabTitle(0, "named")
            model.setTabCommand(0, "")
        }
        let saved = try #require(model.save())
        #expect(tabs(session).contains { $0.startupCommandRecord == .unsure })
        // With the Tab that was added in the editor.
        return (store, saved, session, untitled ? [nil, "echo two"] : ["echo one", nil, nil])
    }

    @Test(arguments: Clearing.allCases)
    private func aClearedCommandStaysClearedForAnUnsureTab(_ clearing: Clearing) throws {
        let f = try ProjectBackgroundFixture()
        let (store, _, session, expected) = try cleared(f, clearing)
        let model = try updateDraft(store, session)
        #expect(model.validate().warnings[.startupCommands] == nil)
        let saved = try #require(model.save())
        #expect(commands(saved) == expected)
        #expect(ProjectStartupTrust.decide(saved) == .prompt)
        #expect(commands(try update(store, session)) == expected)
    }

    @Test(arguments: Clearing.allCases)
    private func editFromSessionKeepsAClearedCommandCleared(_ clearing: Clearing) async throws {
        let f = try ProjectBackgroundFixture()
        let (store, project, session, expected) = try cleared(f, clearing)
        guard case .success = await store.editProjectForXPC(ProjectWriteRequest(target: project.name, layout: .fromSession(session.id))) else {
            Issue.record("refused"); return
        }
        let saved = try #require(store.projectStore.project(id: project.id))
        #expect(commands(saved) == expected)
        #expect(ProjectStartupTrust.decide(saved) == .prompt)
    }

    /// The Session changed nothing, so what the editor saved stays.
    @Test func aCommandChangedForAnUnsureTabIsKept() async throws {
        for fromCLI in [false, true] {
            let f = try ProjectBackgroundFixture()
            let (store, project, session) = try opened(f, twoTabs)
            let model = editor(store, selecting: project.id)
            model.addTab()
            model.setTabCommand(1, "changed")
            #expect(model.save() != nil)
            #expect(tabs(session).allSatisfy { $0.startupCommandRecord == .unsure })
            if fromCLI {
                guard case .success = await store.editProjectForXPC(ProjectWriteRequest(target: project.name, layout: .fromSession(session.id))) else {
                    Issue.record("refused"); return
                }
            } else {
                try update(store, session)
            }
            #expect(commands(store.projectStore.project(id: project.id)) == ["echo one", "changed", nil])
        }
    }

    /// Without a base nothing says which side is newer.
    @Test func aCommandChangedForAnUnsureTabWithoutABaseWarnsAndIsRefused() async throws {
        let f = try ProjectBackgroundFixture()
        let (store, project, session) = try opened(f, twoTabs)
        let model = editor(store, selecting: project.id)
        model.addTab()
        model.setTabCommand(1, "changed")
        #expect(model.save() != nil)
        session.projectBase = nil
        let next = try updateDraft(store, session)
        #expect(commands(next.draft?.makeProject()) == ["echo one", nil])
        let warning = try #require(next.validate().warnings[.startupCommands])
        #expect(warning.contains("changed") && !warning.contains("echo"))
        guard case .failure(let message) = await store.editProjectForXPC(ProjectWriteRequest(target: project.name, layout: .fromSession(session.id))) else {
            Issue.record("saved"); return
        }
        #expect(message.hasPrefix("layout: saving would remove 1 Tab from the Project"))
        #expect(commands(store.projectStore.project(id: project.id)) == ["echo one", "changed", nil])
    }

    /// Two unsure Tabs hold the text the Project has once: neither is guessed.
    @Test func anUnsureCommandIsNeverSavedMoreOftenThanTheProjectHasIt() throws {
        let f = try ProjectBackgroundFixture()
        let (store, project, session) = try opened(f, [ProjectTab(title: "one", startupCommand: "same"), ProjectTab(title: "two", startupCommand: "same")])
        let model = editor(store, selecting: project.id)
        model.addTab()
        model.setTabCommand(0, "")
        #expect(model.save() != nil)
        session.projectBase = nil
        let next = try updateDraft(store, session)
        #expect(commands(next.draft?.makeProject()) == [nil, nil])
        #expect(next.validate().warnings[.startupCommands]?.contains("same") == true)
    }

    // MARK: - Upgrading after an Update that changed the layout

    /// A file as 1.6.3 leaves it after such an Update: no commands, no seeds.
    private func seedless(_ store: AppStateStore) throws -> HostLayoutSnapshot {
        for pane in store.windows.flatMap(\.sessions).flatMap(\.tree.allPanes) {
            pane.projectBackgroundSeed = nil
            for tab in pane.tabs { tab.projectBackgroundSeed = nil }
        }
        return try snapshot(snapshot(of: store), startup: nil)
    }

    @Test func anOldSnapshotWithoutPlacesTakesCommandsWhenTheLayoutMatches() throws {
        let f = try ProjectBackgroundFixture()
        let (first, _, _) = try opened(f, twoTabs)
        let (store, session) = try relaunch(f, seedless(first))
        #expect(tabs(session).allSatisfy { $0.startupCommandRecord == .sure })
        #expect(commands(try update(store, session)) == ["echo one", "echo two"])
    }

    /// Same title and folder, other commands: either Tab could be either.
    /// The Tab that can't be confused is still settled.
    @Test func anOldSnapshotWithoutPlacesLeavesTabsThatLookAlike() throws {
        let f = try ProjectBackgroundFixture()
        let alike = [ProjectTab(startupCommand: "a"), ProjectTab(startupCommand: "b"), ProjectTab(title: "c", startupCommand: "c")]
        let (first, _, _) = try opened(f, alike)
        let (store, session) = try relaunch(f, seedless(first))
        #expect(tabs(session).map(\.projectStartupCommand) == [nil, nil, "c"])
        let warning = try #require(try updateDraft(store, session).validate().warnings[.startupCommands])
        #expect(warning.contains("\u{201C}a\u{201D}, \u{201C}b\u{201D}") && !warning.contains("\u{201C}c\u{201D}"))
    }

    private enum Mismatch: CaseIterable { case title, folder, tabCount, split }

    @Test(arguments: Mismatch.allCases)
    private func anOldSnapshotWithoutPlacesTakesNothingWhenTheLayoutDiffers(_ mismatch: Mismatch) throws {
        let f = try ProjectBackgroundFixture()
        try FileManager.default.createDirectory(at: f.root.appendingPathComponent("api"), withIntermediateDirectories: true)
        func split(_ direction: SplitDirection) -> ProjectLayout {
            var split = layout(twoTabs)
            split.root = .split(direction: direction, children: twoTabs.map { .pane(.terminal(tabs: [$0])) })
            return split
        }
        let (first, project, _) = try opened(f, mismatch == .split ? split(.horizontal) : layout(twoTabs))
        let old = try seedless(first)
        var changed = project
        switch mismatch {
        case .title: changed.layout = layout([twoTabs[0], ProjectTab(title: "other", startupCommand: "echo two")])
        case .folder: changed.layout = layout([twoTabs[0], ProjectTab(title: "two", workingDirectory: "api", startupCommand: "echo two")])
        case .tabCount: changed.layout = layout(twoTabs + [ProjectTab(title: "three")])
        case .split: changed.layout = split(.vertical)
        }
        try first.projectStore.upsert(changed)
        let (_, session) = try relaunch(f, old)
        #expect(tabs(session).allSatisfy { $0.projectStartupCommand == nil && $0.startupCommandRecord == .notRecorded })
    }

    // MARK: - Editor warning

    @Test func missingCommandWarningShowsAndClearsWhenTyped() throws {
        let f = try ProjectBackgroundFixture()
        let (first, _, before) = try opened(f, twoTabs)
        tabs(before)[0].titleOverride = "renamed"
        let (store, session) = try relaunch(f, snapshot(snapshot(of: first), startup: nil))
        let model = try updateDraft(store, session)
        #expect(model.validate().warnings[.startupCommands]?.contains("\u{201C}echo one\u{201D}") == true)
        model.setRootPath(f.root.path)
        #expect(model.validate().warnings[.startupCommands] != nil, "structure and root edits don't clear it")
        model.setTabCommand(0, "echo one")
        #expect(model.validate().warnings[.startupCommands] == nil)
        #expect(commands(model.save()) == ["echo one", "echo two"])
    }

    @Test func closingATabWithACommandWarnsButSaves() throws {
        let f = try ProjectBackgroundFixture()
        let (store, _, session) = try opened(f, twoTabs)
        try #require(session.tree.allPanes.first).removeTab(id: tabs(session)[0].id)
        let model = try updateDraft(store, session)
        #expect(model.validate().isValid)
        #expect(model.validate().warnings[.startupCommands]?.contains("echo one") == true)
        #expect(commands(model.save()) == ["echo two"])
    }

    @Test func addingATabWarnsAboutNothing() throws {
        let f = try ProjectBackgroundFixture()
        let (store, _, session) = try opened(f, twoTabs)
        try #require(session.tree.allPanes.first).tabs.append(TabRuntime(hostBridgeFactory: .disabled))
        let model = try updateDraft(store, session)
        #expect(model.validate().warnings[.startupCommands] == nil)
        #expect(commands(model.save()) == ["echo one", "echo two", nil])
    }

    // MARK: - CLI

    private func unsettled(_ f: ProjectBackgroundFixture) throws -> (AppStateStore, Project, SessionRuntime) {
        let (first, project, before) = try opened(f, twoTabs)
        try swapTabs(before)
        let (store, session) = try relaunch(f, snapshot(snapshot(of: first), startup: nil))
        return (store, project, session)
    }

    @Test func editFromSessionRefusesWhenACommandCantBePlaced() async throws {
        let f = try ProjectBackgroundFixture()
        let (store, project, session) = try unsettled(f)
        let before = try Data(contentsOf: f.projectsFile)
        guard case .failure(let message) = await store.editProjectForXPC(ProjectWriteRequest(target: project.name, layout: .fromSession(session.id))) else {
            Issue.record("saved"); return
        }
        #expect(message.hasPrefix("startup-commands:"))
        #expect(message.contains("Pane 1 \u{00B7} Tab 1, Pane 1 \u{00B7} Tab 2"))
        #expect(!message.contains("echo"))
        #expect(try Data(contentsOf: f.projectsFile) == before)
    }

    @Test func editFromSessionWithStartupCommandIsNotRefused() async throws {
        let f = try ProjectBackgroundFixture()
        let (store, project, session) = try unsettled(f)
        guard case .success(let reply) = await store.editProjectForXPC(ProjectWriteRequest(target: project.name, layout: .fromSession(session.id), startupCommands: ["echo two", "echo one"])) else {
            Issue.record("refused"); return
        }
        #expect(!reply.warnings.contains { $0.hasPrefix("startup-commands") })
        #expect(commands(store.projectStore.project(id: project.id)) == ["echo two", "echo one"])
    }

    @Test func editFromSessionWarnsWhenATabWithACommandWasClosed() async throws {
        let f = try ProjectBackgroundFixture()
        let (store, project, session) = try opened(f, twoTabs)
        try #require(session.tree.allPanes.first).removeTab(id: tabs(session)[0].id)
        guard case .success(let reply) = await store.editProjectForXPC(ProjectWriteRequest(target: project.name, layout: .fromSession(session.id))) else {
            Issue.record("refused"); return
        }
        let warning = try #require(reply.warnings.first { $0.hasPrefix("startup-commands") })
        #expect(warning.contains("Pane 1 \u{00B7} Tab 1") && !warning.contains("Tab 2") && !warning.contains("echo"))
        #expect(commands(store.projectStore.project(id: project.id)) == ["echo two"])
    }

    @Test func editFromSessionKeepsCommandsAndBothWarnings() async throws {
        for movesRoot in [false, true] {
            let f = try ProjectBackgroundFixture()
            let (store, project, session) = try opened(f, twoTabs + [ProjectTab(title: "three", startupCommand: "echo three")])
            tabs(session)[1].applyReportedWorkingDirectory("/opt/elsewhere")
            try #require(session.tree.allPanes.first).removeTab(id: tabs(session)[0].id)
            let request = ProjectWriteRequest(target: project.name, rootPath: movesRoot ? f.base.path : nil, layout: .fromSession(session.id))
            guard case .success(let reply) = await store.editProjectForXPC(request) else { Issue.record("refused"); return }
            let saved = try #require(store.projectStore.project(id: project.id)?.layout.panes.first?.tabs)
            #expect(saved == [
                ProjectTab(title: "two", workingDirectory: ".", startupCommand: "echo two"),
                ProjectTab(title: "three", workingDirectory: movesRoot ? "root" : ".", startupCommand: "echo three"),
            ])
            #expect(reply.warnings.count == 2)
            #expect(reply.warnings.first?.hasPrefix("layout.panes[0].tabs[0].cwd: This Tab was working outside") == true)
            #expect(reply.warnings.last?.hasPrefix("startup-commands: no Tab has the startup command that was saved for Pane 1 \u{00B7} Tab 1,") == true)
        }
    }

    // MARK: - A one-off on the server the Project now opens on

    private static let gordonApp = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app")

    /// The Project opens on gordon in `/srv` with `saved`; its Session has
    /// Tabs in `folders` there and a one-off in `/srv/app` from before.
    private func staleOneOff(_ f: RemoteProjectFixture, saved: [ProjectTab], folders: [String]) throws -> (Project, SessionRuntime) {
        var project = f.project
        project.rootPath = f.base.path
        project.layout = layout(saved)
        project.remote = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv")
        try f.store.projectStore.upsert(project)
        let session = try #require(f.store.windows.first?.sessions.first)
        let live = folders.map { folder in
            let tab = TabRuntime(remote: RemoteTabSpec(
                server: RemoteServerRef(pin: "aa11", name: "gordon"),
                request: .create(workingDirectory: folder, command: nil, labels: [:], tags: []), channel: FakeRemoteChannel(), clock: TestClock()))
            tab.applyReportedWorkingDirectory(folder)
            return tab
        }
        let pane = PaneRuntime(tabs: live)
        session.tree.root = .leaf(pane)
        session.tree.focusedPaneID = pane.id
        session.linkProject(id: project.id, symbol: nil, symbolName: nil)
        session.remoteOverride = Self.gordonApp
        return (try #require(f.store.projectStore.project(id: project.id)), session)
    }

    private func forgetCommandsAndPlaces(_ session: SessionRuntime) {
        for tab in tabs(session) {
            tab.projectStartupCommand = nil
            tab.startupCommandRecord = .notRecorded
            tab.projectBackgroundSeed = nil
        }
    }

    /// Measured from `/srv/app` both live Tabs look like the saved ones, but
    /// the first is the second saved Tab's folder.
    @Test func aStaleOneOffNeverGivesACommandToAnotherTab() throws {
        let f = try RemoteProjectFixture(plainSession: true)
        defer { f.tearDown() }
        let (project, session) = try staleOneOff(
            f, saved: [ProjectTab(workingDirectory: "web", startupCommand: "make web"), ProjectTab(workingDirectory: "app/web", startupCommand: "make app")],
            folders: ["/srv/app/web", "/srv/app/app/web"])
        forgetCommandsAndPlaces(session)
        f.store.settleRestoredStartupCommands(of: session, from: project)
        #expect(tabs(session).map(\.projectStartupCommand) == [nil, nil])
        #expect(tabs(session).allSatisfy { $0.startupCommandRecord == .notRecorded })
    }

    @Test func commandsSettleAfterASaveFromAStaleOneOff() async throws {
        let f = try RemoteProjectFixture(plainSession: true)
        defer { f.tearDown() }
        let (project, session) = try staleOneOff(f, saved: [ProjectTab()], folders: ["/srv/app/web", "/srv/web"])
        for (tab, command) in zip(tabs(session), ["make app", "make web"]) { tab.projectStartupCommand = command }
        guard case .success = await f.store.editProjectForXPC(ProjectWriteRequest(target: project.name, layout: .fromSession(session.id))) else {
            Issue.record("refused"); return
        }
        let saved = try #require(f.store.projectStore.project(id: project.id))
        #expect(saved.layout.panes.flatMap(\.tabs).map(\.workingDirectory) == ["app/web", "web"])
        for oneOff in [Self.gordonApp, nil] {
            session.remoteOverride = oneOff
            forgetCommandsAndPlaces(session)
            f.store.settleRestoredStartupCommands(of: session, from: saved)
            #expect(tabs(session).map(\.projectStartupCommand) == ["make app", "make web"])
            #expect(tabs(session).allSatisfy { $0.startupCommandRecord == .sure })
        }
    }

    // MARK: - A remote Tab in a Project that opens on this Mac

    /// A Project that opens here with `saved`, and its Session with a remote
    /// Tab and then a local one in `folder`, restored without commands.
    private func mixedSession(_ f: RemoteProjectFixture, saved: [ProjectTab], remote reported: String?, local folder: String) throws -> (Project, SessionRuntime) {
        var project = f.project
        project.rootPath = f.base.path
        project.layout = layout(saved)
        project.remote = nil
        project.opensOn = .thisMac
        try f.store.projectStore.upsert(project)
        let session = try #require(f.store.windows.first?.sessions.first)
        let remote = TabRuntime(remote: RemoteTabSpec(
            server: RemoteServerRef(pin: "aa11", name: "gordon"),
            request: .create(workingDirectory: nil, command: nil, labels: [:], tags: []), channel: FakeRemoteChannel(), clock: TestClock()))
        if let reported { remote.applyReportedWorkingDirectory(reported) }
        let pane = PaneRuntime(tabs: [remote, TabRuntime(workingDirectory: folder, hostBridgeFactory: .disabled)])
        session.tree.root = .leaf(pane)
        session.tree.focusedPaneID = pane.id
        session.linkProject(id: project.id, symbol: nil, symbolName: nil)
        forgetCommandsAndPlaces(session)
        return (try #require(f.store.projectStore.project(id: project.id)), session)
    }

    @Test func commandsSettleInALocalProjectWithARemoteTab() throws {
        let f = try RemoteProjectFixture(plainSession: true)
        defer { f.tearDown() }
        let (project, session) = try mixedSession(
            f, saved: [ProjectTab(startupCommand: "make serve"), ProjectTab(workingDirectory: "src", startupCommand: "make src")],
            remote: nil, local: f.base.path + "/src")
        f.store.settleRestoredStartupCommands(of: session, from: project)
        #expect(tabs(session).map(\.projectStartupCommand) == ["make serve", "make src"])
        #expect(tabs(session).allSatisfy { $0.startupCommandRecord == .sure })
    }

    /// The remote Tab opened at `web`'s place, but a save gives it the
    /// Project's folder, which is the other saved Tab.
    @Test func aMovedRemoteTabIsNotGivenACommand() throws {
        let f = try RemoteProjectFixture(plainSession: true)
        defer { f.tearDown() }
        let (project, session) = try mixedSession(
            f, saved: [ProjectTab(workingDirectory: "web", startupCommand: "make web"), ProjectTab(startupCommand: "make root")],
            remote: nil, local: f.base.path)
        for (index, tab) in tabs(session).enumerated() { tab.projectBackgroundSeed = ProjectBackgroundSeed(slot: 0, tab: index, value: nil) }
        f.store.settleRestoredStartupCommands(of: session, from: project)
        #expect(tabs(session).map(\.projectStartupCommand) == [nil, "make root"])
    }

    /// With no folder on this Mac a local Tab's folder is unknown. It must not
    /// become the root, which would make it look like the third saved Tab.
    @Test func restoredCommandsSettleWithoutAFolder() throws {
        let f = try RemoteProjectFixture(plainSession: true)
        defer { f.tearDown() }
        var project = f.project
        project.rootPath = ""
        project.remote = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app")
        project.layout = layout([
            ProjectTab(workingDirectory: "web", startupCommand: "make web"), ProjectTab(workingDirectory: "src", startupCommand: "make src"),
            ProjectTab(startupCommand: "make root"),
        ])
        try f.store.projectStore.upsert(project)
        func remote(_ folder: String) -> TabRuntime {
            let tab = TabRuntime(remote: RemoteTabSpec(
                server: RemoteServerRef(pin: "aa11", name: "gordon"),
                request: .create(workingDirectory: nil, command: nil, labels: [:], tags: []), channel: FakeRemoteChannel(), clock: TestClock()))
            tab.applyReportedWorkingDirectory(folder)
            return tab
        }
        let session = try #require(f.store.windows.first?.sessions.first)
        let pane = PaneRuntime(tabs: [remote("/srv/app/web"), TabRuntime(workingDirectory: f.base.path, hostBridgeFactory: .disabled), remote("/srv/app")])
        session.tree.root = .leaf(pane)
        session.tree.focusedPaneID = pane.id
        session.linkProject(id: project.id, symbol: nil, symbolName: nil)
        forgetCommandsAndPlaces(session)
        for (index, tab) in tabs(session).enumerated() { tab.projectBackgroundSeed = ProjectBackgroundSeed(slot: 0, tab: index, value: nil) }
        f.store.settleRestoredStartupCommands(of: session, from: project)
        #expect(tabs(session).map(\.projectStartupCommand) == ["make web", "make src", "make root"])
        #expect(tabs(session).allSatisfy { $0.startupCommandRecord == .sure })
    }

    // MARK: - Approvals

    private func approved(_ f: ProjectBackgroundFixture) throws -> (AppStateStore, SessionRuntime) {
        let (first, project, _) = try opened(f, twoTabs)
        try approve(project, in: first)
        return try relaunch(f, snapshot(of: first))
    }

    private func approve(_ project: Project, in store: AppStateStore) throws {
        var trusted = project
        trusted.runStartupCommandsOnOpen = true
        trusted.approvedCommandsHash = project.startupCommandsHash
        try store.projectStore.upsert(trusted)
    }

    @Test func carriedCommandsKeepTheirApproval() throws {
        let f = try ProjectBackgroundFixture()
        let (store, session) = try approved(f)
        #expect(ProjectStartupTrust.decide(try update(store, session)) == .runWithoutPrompt)
    }

    @Test func aMovedCommandAsksAgain() throws {
        let f = try ProjectBackgroundFixture()
        let (store, session) = try approved(f)
        try swapTabs(session)
        #expect(ProjectStartupTrust.decide(try update(store, session)) == .prompt)
    }
}
