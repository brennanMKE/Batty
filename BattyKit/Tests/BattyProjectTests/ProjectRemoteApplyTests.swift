// ProjectRemoteApplyTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

@MainActor
struct ProjectRemoteApplyTests {
    private let themes = Array(BattyThemeCatalog.allThemes.prefix(3))

    private func store(_ fixture: ProjectBackgroundFixture, backend: any ProjectSyncBackend) -> AppStateStore {
        let defaults = fixture.testDefaults.defaults
        defaults.set(true, forKey: ThemePreference.migrationDoneKey)
        defaults.set(themes[1].name, forKey: ThemePreference.darkDefaultsKey)
        defaults.set(themes[2].name, forKey: ThemePreference.lightDefaultsKey)
        let store = fixture.appStore()
        store.projectSyncBackendFactory = { backend }
        return store
    }

    private func shared(_ fixture: ProjectBackgroundFixture, name: String = "Stored") -> Project {
        var project = fixture.project(name: name, background: projectBackgroundValue(path: nil))
        project.isShared = true
        project.symbol = .terminal
        return project
    }

    private func add(_ store: AppStateStore, _ project: Project) throws -> Project {
        try store.projectStore.upsert(project)
        return try #require(store.projectStore.project(id: project.id))
    }

    private func open(_ store: AppStateStore, _ project: Project) throws -> SessionRuntime {
        try store.openProject(id: project.id, mode: .openNew, contentFactory: noContent).session
    }

    /// Another Mac's newer save of `stored`, merged on this Mac.
    @discardableResult
    private func receive(_ store: AppStateStore, _ backend: LocalOnlyProjectSyncBackend, _ stored: Project, offset: TimeInterval = 60, _ change: (inout ProjectSyncRecord) -> Void) -> ProjectSyncRecord {
        var record = stored.syncRecord(home: NSHomeDirectory())
        record.modifiedAt = (stored.modifiedAt ?? .now).addingTimeInterval(offset)
        change(&record)
        var entries = backend.snapshot()
        entries[record.id] = .record(record)
        backend.receive(entries)
        store.projectStore.mergeRemote()
        return record
    }

    private func uses(_ theme: GhosttyThemeDefinition, _ session: SessionRuntime) -> Bool {
        let tabs = session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs)
        let expected = theme.toTerminalTheme()
        return !tabs.isEmpty && tabs.allSatisfy { $0.terminal.controller.theme == expected }
    }

    @Test func aRemoteSymbolChangeUpdatesTheOpenSessionOfThatProject() throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let project = try add(store, shared(fixture))
        let session = try open(store, project)
        #expect(session.projectSymbol == .terminal)

        receive(store, backend, project) { $0.symbol = .hammer }
        #expect(session.projectSymbol == .hammer)
        #expect(session.projectSymbolName == nil)

        let stored = try #require(store.projectStore.project(id: project.id))
        receive(store, backend, stored) { $0.symbolName = "hammer.circle" }
        #expect(session.projectSymbolName == "hammer.circle")
    }

    @Test func aRemoteColorNameBackgroundAndOpacityChangeReachTheOpenSession() throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let project = try add(store, shared(fixture))
        let session = try open(store, project)
        let changed = TerminalBackgroundSettings(imagePath: nil, fit: .contain, position: .topRight, imageOpacity: 0.15, terminalOpacity: 0.3, opacityAffectsCells: true)

        receive(store, backend, project) {
            $0.name = "Renamed Elsewhere"
            $0.customColor = "#123456"
            $0.background = ProjectSyncBackground(changed, image: .unspecified)
        }

        let stored = try #require(store.projectStore.project(id: project.id))
        #expect(stored.customColorHex != nil)
        #expect(session.title == "Renamed Elsewhere")
        #expect(session.titleOverride)
        #expect(session.colorIndex == stored.color.rawValue)
        #expect(session.backgroundOverride?.imageOpacity == 0.15)
        #expect(session.backgroundOverride?.terminalOpacity == 0.3)
        #expect(session.tree.allPanes[0].sessionBackgroundOverride?.terminalOpacity == 0.3)
    }

    @Test func aRemoteThemeChangeReThemesTheOpenSession() throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let project = try add(store, shared(fixture))
        let session = try open(store, project)
        #expect(uses(themes[1], session))

        receive(store, backend, project) { $0.theme = .both(themes[0].name) }

        #expect(session.themeOverride == .both(themes[0].name))
        #expect(uses(themes[0], session))
    }

    @Test func aRemoteChangeKeepsSidebarOverridesOfFieldsItDidNotChange() throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        var initial = shared(fixture)
        initial.theme = .both(themes[0].name)
        let project = try add(store, initial)
        let session = try open(store, project)
        let window = try #require(store.windows.first { $0.sessions.contains { $0 === session } })
        window.renameSession(id: session.id, to: "My Own Name")
        window.setSessionColor(id: session.id, to: SessionColor.pink.rawValue)
        session.themeOverride = .both(themes[2].name)
        #expect(project.color != .pink)

        receive(store, backend, project) { $0.symbol = .hammer }

        #expect(session.projectSymbol == .hammer)
        #expect(session.title == "My Own Name")
        #expect(session.colorIndex == SessionColor.pink.rawValue)
        #expect(session.themeOverride == .both(themes[2].name))
        #expect(session.backgroundOverride == projectBackgroundValue(path: nil))
    }

    @Test func aRemoteChangeLeavesSessionsOfOtherProjectsAndPlainSessionsAlone() throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let project = try add(store, shared(fixture))
        let other = try add(store, shared(fixture, name: "Other"))
        _ = try open(store, project)
        let otherSession = try open(store, other)
        let window = try #require(store.windows.first)
        let plain = window.addSession(title: "Plain")
        window.renameSession(id: plain.id, to: "Plain Name")
        window.setSessionColor(id: plain.id, to: SessionColor.pink.rawValue)

        receive(store, backend, project) {
            $0.symbol = .hammer
            $0.name = "Renamed"
            $0.color = .orange
            $0.background = ProjectSyncBackground(secondBackgroundValue(path: nil), image: .unspecified)
        }

        #expect(otherSession.projectSymbol == .terminal)
        #expect(otherSession.title == "Other")
        #expect(otherSession.colorIndex == SessionColor.teal.rawValue)
        #expect(otherSession.backgroundOverride == projectBackgroundValue(path: nil))
        #expect(plain.title == "Plain Name")
        #expect(plain.colorIndex == SessionColor.pink.rawValue)
        #expect(plain.projectSymbol == nil)
    }

    @Test func aRemoteChangeReachesTheSessionInEveryWindow() throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let project = try add(store, shared(fixture))
        let first = try open(store, project)
        let secondWindow = store.openWindowRuntime(for: WindowID())
        let tree = try ProjectTreeBuilder.build(project: project, contentFactory: noContent, isSessionSelected: true)
        let second = secondWindow.addProjectSession(project, tree: tree, background: projectBackgroundValue(path: nil))

        receive(store, backend, project) {
            $0.symbol = .hammer
            $0.name = "Renamed"
        }

        #expect(first.projectSymbol == .hammer)
        #expect(second.projectSymbol == .hammer)
        #expect(first.title == "Renamed")
        #expect(second.title == "Renamed")
    }

    // MARK: - A title the user gave (#1218)

    private func window(_ store: AppStateStore, of session: SessionRuntime) throws -> WindowRuntime {
        try #require(store.windows.first { $0.sessions.contains { $0 === session } })
    }

    @Test func aRenameOnAnotherMacKeepsATitleTheUserGave() throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let project = try add(store, shared(fixture))
        let session = try open(store, project)
        try window(store, of: session).renameSession(id: session.id, to: "My own title")

        receive(store, backend, project) {
            $0.name = "Renamed Elsewhere"
            $0.color = .orange
        }

        #expect(store.projectStore.project(id: project.id)?.name == "Renamed Elsewhere")
        #expect(session.title == "My own title" && session.titleOverride)
        #expect(session.colorIndex == SessionColor.orange.rawValue, "the rest still follows")
        // A rename on this Mac still reaches it (#0653).
        let before = try #require(store.projectStore.project(id: project.id))
        var renamed = before
        renamed.name = "Renamed Here"
        try store.projectStore.upsert(renamed)
        store.applyProjectSave(previous: before, saved: renamed)
        #expect(session.title == "Renamed Here")
    }

    /// A Project "Clash" from another Mac that shows as "Clash 2" here, and
    /// this Mac's own "Clash".
    private func clash(_ fixture: ProjectBackgroundFixture, _ store: AppStateStore, _ backend: LocalOnlyProjectSyncBackend) throws -> (own: Project, synced: Project) {
        var own = fixture.project(name: "Clash", background: projectBackgroundValue(path: nil))
        own.isShared = false
        own = try add(store, own)
        var theirs = shared(fixture, name: "Clash")
        theirs.modifiedAt = .now
        receive(store, backend, theirs) { _ in }
        let synced = try #require(store.projectStore.project(id: theirs.id))
        #expect(synced.name == "Clash 2", "test setup")
        return (own, synced)
    }

    @Test(arguments: [true, false])
    func theEndOfAClashKeepsOnlyATitleTheUserGave(titled: Bool) throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let (own, synced) = try clash(fixture, store, backend)
        let session = try open(store, synced)
        #expect(session.title == "Clash 2")
        if titled { try window(store, of: session).renameSession(id: session.id, to: "My own title") }

        try store.projectStore.delete(id: own.id)
        store.projectStore.mergeRemote()

        #expect(store.projectStore.project(id: synced.id)?.name == "Clash")
        #expect(session.title == (titled ? "My own title" : "Clash"))
    }

    @Test func onlyTheSessionWithoutItsOwnTitleFollowsTheRename() throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let project = try add(store, shared(fixture))
        let titled = try open(store, project), plain = try open(store, project)
        try window(store, of: titled).renameSession(id: titled.id, to: "My own title")

        receive(store, backend, project) { $0.name = "Renamed Elsewhere" }

        #expect(titled.title == "My own title")
        #expect(plain.title == "Renamed Elsewhere")
    }

    /// As one restored after a rename that was merged while it wasn't open.
    @Test func aSessionThatMissedARenameFollowsTheNextOne() throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let project = try add(store, shared(fixture))
        let session = try open(store, project)
        let apply = store.projectStore.onRemoteMerge
        store.projectStore.onRemoteMerge = nil
        receive(store, backend, project) { $0.name = "Second" }
        store.projectStore.onRemoteMerge = apply
        #expect(session.title == "Stored" && session.projectBase?.project.name == "Stored")

        let second = try #require(store.projectStore.project(id: project.id))
        #expect(second.name == "Second")
        receive(store, backend, second) { $0.name = "Third" }
        #expect(session.title == "Third")
    }

    /// The title is the user's edit of the newest name, as it was before.
    @Test func aKeptTitleCausesNoQuestionInTheNextUpdate() throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let project = try add(store, shared(fixture))
        let session = try open(store, project)
        try window(store, of: session).renameSession(id: session.id, to: "My own title")
        receive(store, backend, project) { $0.name = "Renamed Elsewhere" }

        #expect(session.projectBase?.project.name == "Renamed Elsewhere")
        let model = ProjectEditorViewModel(store: store.projectStore, folders: .allPresent(), backgrounds: store.projectBackgrounds)
        model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .update(project.id), store: store)))
        #expect(model.openConflicts.isEmpty)
        #expect(model.draft?.name == "My own title")
    }

    @Test func anOlderRemoteRecordChangesNoOpenSession() throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let project = try add(store, shared(fixture))
        let session = try open(store, project)
        let beforeMerge = store.projectStore.project(id: project.id)
        let forward = store.projectStore.onRemoteMerge
        var calls = 0
        store.projectStore.onRemoteMerge = { calls += 1; forward?($0) }

        receive(store, backend, project, offset: -60) {
            $0.symbol = .hammer
            $0.name = "Renamed"
        }

        #expect(calls == 0)
        #expect(store.projectStore.project(id: project.id) == beforeMerge)
        #expect(session.projectSymbol == .terminal)
        #expect(session.title == "Stored")
    }

    enum Removal: CaseIterable { case unshare, delete }

    @Test(arguments: Removal.allCases)
    func aRemoteUnshareOrDeleteDoesNotTouchTheOpenSession(_ removal: Removal) throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let project = try add(store, shared(fixture))
        let session = try open(store, project)
        let colorIndex = session.colorIndex
        var calls = 0
        store.projectStore.onRemoteMerge = { _ in calls += 1 }

        switch removal {
        case .unshare: backend.receive([:])
        case .delete: backend.receive([project.id: .tombstone(deletedAt: (project.modifiedAt ?? .now).addingTimeInterval(60))])
        }
        store.projectStore.mergeRemote()

        switch removal {
        case .unshare: #expect(store.projectStore.project(id: project.id)?.isShared == false)
        case .delete: #expect(store.projectStore.project(id: project.id) == nil)
        }
        #expect(calls == 0)
        #expect(session.projectSymbol == .terminal)
        #expect(session.title == "Stored")
        #expect(session.colorIndex == colorIndex)
        #expect(session.backgroundOverride == projectBackgroundValue(path: nil))
    }

    @Test func aNewRemoteProjectOpensNothingAndChangesNoSession() throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = store(fixture, backend: backend)
        let project = try add(store, shared(fixture))
        let session = try open(store, project)
        let sessionCount = store.windows.flatMap(\.sessions).count
        var calls = 0
        store.projectStore.onRemoteMerge = { _ in calls += 1 }
        var record = shared(fixture, name: "Incoming").syncRecord(home: NSHomeDirectory())
        record.modifiedAt = Date.now.addingTimeInterval(60)
        var entries = backend.snapshot()
        entries[record.id] = .record(record)

        backend.receive(entries)
        store.projectStore.mergeRemote()

        #expect(store.projectStore.project(id: record.id) != nil)
        #expect(calls == 0)
        #expect(store.windows.flatMap(\.sessions).count == sessionCount)
        #expect(session.title == "Stored")
    }

    @Test func aRemoteChangeNeverAsksForTheSharedImageFolder() async throws {
        let world = try SharedImageWorld()
        try world.store.upsert(world.project(path: nil))
        let project = try #require(world.store.projects.first)
        let session = try world.appStore.openProject(id: project.id, mode: .openNew, contentFactory: SharedImageWorld.noContent).session
        await world.pass(userInitiated: false)
        world.fake.resetCalls()
        let digest = String(repeating: "a", count: 64)
        var record = project.syncRecord(home: NSHomeDirectory())
        record.modifiedAt = (project.modifiedAt ?? .now).addingTimeInterval(60)
        record.layout = ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(background: secondBackgroundValue(path: nil), image: .custom(digest: digest, name: "Canal"))])))
        world.backend.receive([record.id: .record(record)])

        world.store.mergeRemote()
        await world.pass(userInitiated: false)

        #expect(session.projectSymbol == project.symbol)
        #expect(!world.fake.calls.contains(.availability))
        #expect(!world.fake.calls.contains(.list))
        #expect(!world.fake.calls.contains(.requestDownload(digest)))
        #expect(!world.fixture.testDefaults.defaults.bool(forKey: SharedProjectImages.folderWasReachedKey))
    }

    @Test func aRemoteChangeThroughICloudKeyValueStoreReachesTheOpenSession() async throws {
        let fixture = try ProjectBackgroundFixture()
        let keyValues = FakeKeyValueStore()
        let center = NotificationCenter()
        let thisMac = ICloudKeyValueProjectSyncBackend(
            store: keyValues, notificationCenter: center, clock: { Date() },
            hasEntitlement: { true }, hasAccount: { true })
        let otherMac = ICloudKeyValueProjectSyncBackend(
            store: keyValues, notificationCenter: NotificationCenter(), clock: { Date() },
            hasEntitlement: { true }, hasAccount: { true })
        let store = store(fixture, backend: thisMac)
        let project = try add(store, shared(fixture))
        let session = try open(store, project)
        var record = project.syncRecord(home: NSHomeDirectory())
        record.modifiedAt = (project.modifiedAt ?? .now).addingTimeInterval(60)
        record.symbol = .hammer
        record.name = "From Other Mac"
        try otherMac.publish(record)

        center.post(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: keyValues,
            userInfo: [
                NSUbiquitousKeyValueStoreChangeReasonKey: NSNumber(value: NSUbiquitousKeyValueStoreServerChange),
                NSUbiquitousKeyValueStoreChangedKeysKey: [ICloudKeyValueProjectSyncBackend.key(for: project.id)],
            ])
        thisMac.finishChanges()
        await store.projectStore.syncTask?.value

        #expect(session.projectSymbol == .hammer)
        #expect(session.title == "From Other Mac")
    }
}
