// ProjectWriteXPCTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

/// A Background Sets catalog served by the fixture's fake fetcher.
@MainActor
enum HostedCatalogFixture {
    static let catalogURL = BackgroundCatalog.builtInURL
    static let imageURL = URL(string: "https://batty.sstools.co/backgrounds/one-01.png")!
    static let setName = "Set one"
    static let title = "Title one-01"

    static func serve(_ fixture: ProjectBackgroundFixture, browsed: Bool = true, image: Bool = true) throws {
        fixture.catalogFetcher.set(.ok(CatalogJSON.data(CatalogJSON.catalog())), for: catalogURL)
        if image {
            fixture.catalogFetcher.set(.ok(try BackgroundTestImage.encoded()), for: imageURL)
        }
        if browsed { SettingsPreference.markBackgroundCatalogsBrowsed(defaults: fixture.testDefaults.defaults) }
    }
}

@MainActor
struct ProjectWriteXPCTests {
    private func create(_ store: AppStateStore, _ request: ProjectWriteRequest) async -> CLIOutcome<ProjectWriteReply> {
        await store.createProjectForXPC(request)
    }

    private func reply(_ outcome: CLIOutcome<ProjectWriteReply>) -> ProjectWriteReply? {
        if case .success(let reply) = outcome { return reply }
        if case .failure(let message) = outcome { Issue.record("failed: \(message)") }
        return nil
    }

    private func failure(_ outcome: CLIOutcome<ProjectWriteReply>) -> String? {
        if case .failure(let message) = outcome { return message }
        return nil
    }

    @Test func createSavesALocalProjectWithDefaults() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let made = try #require(reply(await create(store, ProjectWriteRequest(name: "Demo", rootPath: f.root.path))))
        #expect(made.created && made.paneCount == 1 && made.tabCount == 1)
        let saved = try #require(store.projectStore.project(named: "Demo"))
        #expect(saved.color == .blue && saved.symbol == .folder)
        #expect(saved.layout == .preset(.singlePane))
        #expect(!saved.isShared && saved.approvedCommandsHash == nil && saved.runStartupCommandsOnOpen)
        #expect(saved.background == nil && saved.theme == nil)
    }

    @Test func createWithAnExistingNameIgnoringCaseFailsAndLeavesTheFileByteIdentical() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let demo = f.project(name: "Demo", background: nil)
        try store.projectStore.upsert(demo)
        let before = try Data(contentsOf: f.projectsFile)
        let message = try #require(failure(await create(store, ProjectWriteRequest(name: "demo", rootPath: f.root.path))))
        #expect(message.hasPrefix("a Project named \"Demo\" already exists"))
        #expect(message.contains(demo.id.uuidString))
        #expect(message.contains(demo.rootPath))
        #expect(message.contains("not open"))
        #expect(message.contains("batty project edit \(demo.id.uuidString)"))
        #expect(message.contains("pick another name"))
        #expect(!message.contains("--from-session"))
        #expect(try Data(contentsOf: f.projectsFile) == before)
    }

    @Test func createFromSessionWithATakenNameSuggestsEditFromSession() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session(1)
        let store = f.appStore(sessions: [session])
        let demo = f.project(name: "Demo", background: nil)
        try store.projectStore.upsert(demo)
        let before = try Data(contentsOf: f.projectsFile)
        let message = try #require(failure(await create(store, ProjectWriteRequest(name: "Demo", rootPath: f.root.path, layout: .fromSession(nil), callerSessionID: session.id))))
        #expect(message.contains("batty project edit \(demo.id.uuidString) --from-session"))
        #expect(try Data(contentsOf: f.projectsFile) == before)
    }

    @Test func nameClashMessageSaysOpenForAnOpenProject() throws {
        let f = try ProjectBackgroundFixture()
        let message = AppStateStore.nameClashMessage(f.project(name: "Demo", background: nil), isOpen: true, creating: true, fromSession: false)
        #expect(message.contains(", open)"))
        #expect(!message.contains("not open"))
    }

    @Test func createWithAMissingFolderWarns() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let gone = f.base.appendingPathComponent("gone").path
        let created = try #require(reply(await create(store, ProjectWriteRequest(name: "A", rootPath: gone))))
        #expect(created.rootPath == gone)
        #expect(created.warnings == ["path: This folder isn't on this Mac. The Project can't open here until it is."])
        #expect(store.projectStore.project(named: "A")?.rootPath == gone)
        #expect(!FileManager.default.fileExists(atPath: gone))
    }

    @Test func createRejectsARelativeRoot() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        #expect(failure(await create(store, ProjectWriteRequest(name: "A", rootPath: "relative")))?.hasPrefix("path:") == true)
        #expect(store.projectStore.projects.isEmpty)
    }

    @Test func createWithStartupCommandsLeavesThemUnapproved() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        _ = reply(await create(store, ProjectWriteRequest(name: "Cmds", rootPath: f.root.path, startupCommands: ["echo hi"])))
        let saved = try #require(store.projectStore.project(named: "Cmds"))
        #expect(saved.layout.panes[0].tabs[0].startupCommand == "echo hi")
        #expect(saved.approvedCommandsHash == nil)
        #expect(ProjectStartupTrust.decide(saved) == .prompt)
    }

    @Test func moreStartupCommandsThanTabsFails() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let message = failure(await create(store, ProjectWriteRequest(name: "A", rootPath: f.root.path, layout: .preset("horizontalSplit"), startupCommands: ["a", "b", "c"])))
        #expect(message == "startup-command: 3 startup commands but only 2 terminal Tabs")
        #expect(store.projectStore.projects.isEmpty)
    }

    @Test func createWithALayoutDocumentBuildsTheTopology() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let document = try ProjectLayoutDocument.parse(Data("""
        {"preset":"mainLeftTwoRight","panes":[
          {"kind":"terminal","tabs":[{"title":"server","cwd":".","command":"npm run dev"},{"cwd":"."}]},
          {"kind":"git-status","repository":"."},{"kind":"process-status"}],"focusedPane":1}
        """.utf8))
        let made = try #require(reply(await create(store, ProjectWriteRequest(name: "Web", rootPath: f.root.path, layout: .document(document)))))
        #expect(made.paneCount == 3 && made.tabCount == 2)
        let saved = try #require(store.projectStore.project(named: "Web"))
        #expect(saved.layout.preset == .mainLeftTwoRight)
        #expect(saved.layout.panes.map(\.kind) == [.terminal, .gitStatus, .processStatus])
        #expect(saved.layout.panes[0].tabs[0].title == "server")
        #expect(saved.layout.focusedSlot == 1)
    }

    @Test func aLayoutWithABadKindFailsNamingTheField() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let document = ProjectLayoutDocument(preset: "singlePane", panes: [.init(kind: "termnial")])
        let message = failure(await create(store, ProjectWriteRequest(name: "A", rootPath: f.root.path, layout: .document(document))))
        #expect(message?.hasPrefix("panes[0].kind:") == true)
        #expect(store.projectStore.projects.isEmpty)
    }

    @Test func aLayoutWithARejectedCommandFailsNamingTheField() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let document = ProjectLayoutDocument(preset: "singlePane", panes: [.init(kind: "terminal", tabs: [.init(command: "echo \u{1B}x")])])
        let message = failure(await create(store, ProjectWriteRequest(name: "A", rootPath: f.root.path, layout: .document(document))))
        #expect(message?.hasPrefix("layout.panes[0].tabs[0].command:") == true)
        #expect(store.projectStore.projects.isEmpty)
    }

    /// Non-default in every field the edit must keep.
    private func rich(_ f: ProjectBackgroundFixture, store: AppStateStore) async throws -> Project {
        let path = try await f.copy()
        var layout = ProjectLayout.preset(.horizontalSplit)
        var pane = ProjectPane.terminal(tabs: [ProjectTab(title: "t", workingDirectory: ".", startupCommand: "ls", background: secondBackgroundValue(path: path))])
        pane.background = projectBackgroundValue(path: path)
        layout.root = layout.root.withPanes([pane, .terminal()])
        layout.splitFractions = [[0.3, 0.7]]
        var project = Project(
            name: "Rich", rootPath: f.root.path, color: .violet, symbol: .chip, layout: layout,
            runStartupCommandsOnOpen: true, approvedCommandsHash: "abc", lastOpenedAt: Date(timeIntervalSince1970: 1_700_000_000),
            customColorHex: "#123456", background: projectBackgroundValue(path: path), theme: ThemePair(dark: "Batty Dark", light: "Batty Light"))
        project.notificationsMuted = true
        try store.projectStore.upsert(project)
        return try #require(store.projectStore.project(id: project.id))
    }

    @Test func editChangesOnlyTheGivenFields() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let stored = try await rich(f, store: store)
        let made = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "rich", color: "green"))))
        #expect(!made.created && made.appliesOnNextOpen.isEmpty)
        var expected = stored
        expected.color = .green
        expected.customColorHex = nil
        var saved = try #require(store.projectStore.project(id: stored.id))
        saved.modifiedAt = expected.modifiedAt
        #expect(saved == expected)
    }

    @Test func editRenameCollisionFails() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        try store.projectStore.upsert(f.project(name: "One", background: nil))
        let two = f.project(name: "Two", background: nil)
        try store.projectStore.upsert(two)
        let message = try #require(failure(await store.editProjectForXPC(ProjectWriteRequest(target: "One", name: "TWO"))))
        #expect(message.hasPrefix("a Project named \"Two\" already exists"))
        #expect(message.contains(two.id.uuidString))
        #expect(message.hasSuffix("pick another name"))
        #expect(!message.contains("project edit"))
    }

    @Test func editReplacesTheLayoutAndReportsAppliesOnNextOpen() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let stored = try await rich(f, store: store)
        let session = try store.openProject(id: stored.id, mode: .openNew, contentFactory: noContent).session
        let panesBefore = session.tree.allPanes.count
        let made = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: stored.id.uuidString, layout: .preset("twoByTwoGrid")))))
        #expect(made.appliesOnNextOpen == ["layout"] && made.paneCount == 4)
        #expect(store.projectStore.project(id: stored.id)?.layout == .preset(.twoByTwoGrid))
        #expect(session.tree.allPanes.count == panesBefore)
    }

    @Test func editAppliesNameColorAndBackgroundToAnOpenSession() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let stored = try await rich(f, store: store)
        let session = try store.openProject(id: stored.id, mode: .openNew, contentFactory: noContent).session
        _ = reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Rich", name: "Renamed", color: "teal", terminalOpacityPercent: 40)))
        #expect(session.title == "Renamed")
        #expect(session.sessionColor == .teal)
        #expect(session.backgroundOverride?.terminalOpacity == 0.4)
        #expect(session.tree.allPanes.count == 2)
    }

    @Test func editPassesTheStoredProjectAsPrevious() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let stored = try await rich(f, store: store)
        let session = try store.openProject(id: stored.id, mode: .openNew, contentFactory: noContent).session
        let window = try #require(store.windows.first { $0.sessions.contains { $0.id == session.id } })
        window.setSessionColor(id: session.id, to: SessionColor.amber.rawValue)
        _ = reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Rich", name: "Renamed")))
        #expect(session.title == "Renamed")
        #expect(session.sessionColor == .amber)
    }

    @Test func editOfAnUnknownNameListsCloseMatches() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        try store.projectStore.upsert(f.project(name: "Website", background: nil))
        let message = failure(await store.editProjectForXPC(ProjectWriteRequest(target: "Webiste", color: "red")))
        #expect(message?.contains("\"Website\"") == true)
    }

    @Test func editOpacityAloneKeepsTheImage() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let stored = try await rich(f, store: store)
        _ = reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Rich", imageOpacityPercent: 60)))
        let saved = try #require(store.projectStore.project(id: stored.id))
        #expect(saved.background?.imagePath == stored.background?.imagePath)
        #expect(saved.background?.imageOpacity == 0.6)
        #expect(saved.background?.fit == stored.background?.fit)
    }

    @Test func editOpacityAloneReplyShowsTheNewOpacity() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        _ = try await rich(f, store: store)
        let edited = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Rich", imageOpacityPercent: 20))))
        #expect(edited.look?.background?.opacity == 20)
    }

    @Test func createReplyEchoesTheSavedLook() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let source = try await f.copy(in: f.appWideFolder, width: 300)
        let digest = try #require(TerminalBackgroundImageImporter.digest(ofPath: source))
        let made = try #require(reply(await create(store, ProjectWriteRequest(
            name: "Agent Sweep S1", rootPath: f.root.path, color: "green", symbol: "hammer",
            background: .myImage(digest: digest), imageOpacityPercent: 15))))
        let look = try #require(made.look)
        #expect(look.color == "green" && look.symbol == "hammer")
        #expect(look.background?.digest == digest && look.background?.id == digest)
        #expect(look.background?.opacity == 15)
        #expect(store.projectListReplyForXPC().projects.first { $0.id == made.id }?.look == look)
    }

    @Test func hostedBackgroundLookCarriesTheBackgroundListID() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let store = f.appStore()
        let made = try #require(reply(await create(store, ProjectWriteRequest(
            name: "Space", rootPath: f.root.path, background: .hosted(set: "set ONE", title: "title one-01")))))
        guard case .success(let listed) = await store.backgroundListForXPC(BackgroundListRequest()) else {
            Issue.record("background list failed"); return
        }
        let listedID = try #require(listed.images.first {
            $0.source == .hosted && $0.set == HostedCatalogFixture.setName && $0.title == HostedCatalogFixture.title
        }?.id)
        #expect(made.look?.background?.id == listedID)
        #expect(listedID == HostedCatalogFixture.imageURL.absoluteString)
    }

    @Test func opacityWithoutAnImageFails() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let message = failure(await create(store, ProjectWriteRequest(name: "A", rootPath: f.root.path, imageOpacityPercent: 20)))
        #expect(message == "opacity: --opacity needs an image")
    }

    @Test func noBackgroundClearsIt() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let stored = try await rich(f, store: store)
        let edited = reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Rich", background: ProjectWriteRequest.BackgroundChoice.none)))
        let saved = try #require(store.projectStore.project(id: stored.id))
        #expect(saved.background == nil)
        #expect(edited?.look != nil && edited?.look?.background == nil)
        #expect(saved.layout.panes[0].background == stored.layout.panes[0].background)
    }

    @Test func hostedImageBySetAndTitleIsFetchedAndCopiedIntoTheProjectFolder() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let store = f.appStore()
        _ = reply(await create(store, ProjectWriteRequest(
            name: "Space", rootPath: f.root.path,
            background: .hosted(set: "set ONE", title: "title one-01"))))
        let saved = try #require(store.projectStore.project(named: "Space"))
        let path = try #require(saved.background?.imagePath)
        #expect(path.hasPrefix(f.projectFolder.path))
        #expect(saved.background?.imageOpacity == TerminalBackgroundSettings.cliFirstImageOpacity)
        #expect(f.catalogFetcher.count(HostedCatalogFixture.imageURL) == 1)
    }

    @Test func hostedImageOnATabKeepsItsHostedIdentity() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let store = f.appStore()
        let document = ProjectLayoutDocument(preset: "singlePane", panes: [
            .init(kind: "terminal", tabs: [.init(background: .init(id: HostedCatalogFixture.imageURL.absoluteString, opacity: 30))]),
        ])
        _ = reply(await create(store, ProjectWriteRequest(name: "Tabbed", rootPath: f.root.path, layout: .document(document))))
        let tab = try #require(store.projectStore.project(named: "Tabbed")?.layout.panes[0].tabs[0])
        #expect(tab.background?.imageOpacity == 0.3)
        #expect(tab.background?.imagePath?.hasPrefix(f.projectFolder.path) == true)
        guard case .hosted(let url, _)? = tab.image else { Issue.record("not hosted: \(String(describing: tab.image))"); return }
        #expect(url == HostedCatalogFixture.imageURL)
    }

    @Test func aFailedHostedFetchSavesNothing() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f, image: false)
        let store = f.appStore()
        let message = failure(await create(store, ProjectWriteRequest(
            name: "Space", rootPath: f.root.path, background: .hostedID(HostedCatalogFixture.imageURL.absoluteString))))
        #expect(message?.contains("couldn't download") == true)
        #expect(store.projectStore.projects.isEmpty)
    }

    @Test func anUnknownHostedIDIsRefusedWithoutAFetch() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let store = f.appStore()
        let other = "https://example.invalid/evil.png"
        let message = failure(await create(store, ProjectWriteRequest(name: "Space", rootPath: f.root.path, background: .hostedID(other))))
        #expect(message?.contains("no Background Sets image") == true)
        #expect(!f.catalogFetcher.requestedURLs.contains(URL(string: other)!))
        #expect(f.catalogFetcher.count(HostedCatalogFixture.imageURL) == 0)
    }

    @Test func myImageByDigestIsCopiedIntoTheProjectFolder() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let source = try await f.copy(in: f.appWideFolder, width: 300)
        let digest = try #require(TerminalBackgroundImageImporter.digest(ofPath: source))
        _ = reply(await create(store, ProjectWriteRequest(name: "Mine", rootPath: f.root.path, background: .myImage(digest: digest))))
        let path = try #require(store.projectStore.project(named: "Mine")?.background?.imagePath)
        #expect(path.hasPrefix(f.projectFolder.path))
        #expect(TerminalBackgroundImageImporter.digest(ofPath: path) == digest)
    }

    @Test func backgroundFileIsImportedByDigest() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let file = f.base.appendingPathComponent("local.png")
        try BackgroundTestImage.encoded(width: 128).write(to: file)
        _ = reply(await create(store, ProjectWriteRequest(name: "Local", rootPath: f.root.path, background: .file(file.path), imageOpacityPercent: 25)))
        let saved = try #require(store.projectStore.project(named: "Local")?.background)
        #expect(saved.imagePath?.hasPrefix(f.projectFolder.path) == true)
        #expect(saved.imagePath.flatMap(TerminalBackgroundImageImporter.digest(ofPath:)) != nil)
        #expect(saved.imageOpacity == 0.25)
    }

    @Test func anUnreadableProjectsFileRefusesTheWrite() async throws {
        let f = try ProjectBackgroundFixture()
        try f.saveProjectsFile()
        let before = try Data(contentsOf: f.projectsFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: f.projectsFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: f.projectsFile.path) }
        let store = f.appStore()
        let message = failure(await create(store, ProjectWriteRequest(name: "New", rootPath: f.root.path)))
        #expect(message?.contains("can't read the saved Projects file") == true)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: f.projectsFile.path)
        #expect(try Data(contentsOf: f.projectsFile) == before)
    }

    @Test func aSharedProjectEditStillPublishes() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let backend = SwitchableProjectSyncBackend()
        store.projectSyncBackendFactory = { backend }
        var shared = f.project(name: "Shared", background: nil)
        shared.isShared = true
        try store.projectStore.upsert(shared)
        let before = backend.published.count
        _ = reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Shared", color: "red")))
        #expect(backend.published.count == before + 1)
        #expect(store.projectStore.project(named: "Shared")?.isShared == true)
    }

    private func switchableBackend(_ store: AppStateStore) -> SwitchableProjectSyncBackend {
        let backend = SwitchableProjectSyncBackend()
        store.projectSyncBackendFactory = { backend }
        return backend
    }

    @Test func createWithSharedSavesASharedProjectAndPublishesIt() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let backend = switchableBackend(store)
        let made = try #require(reply(await create(store, ProjectWriteRequest(name: "Demo", rootPath: f.root.path, shared: true))))
        let saved = try #require(store.projectStore.project(named: "Demo"))
        #expect(saved.isShared)
        #expect(backend.published.last?.id == saved.id)
        #expect(made.shared == true)
    }

    @Test func createFromSessionWithSharedSavesASharedProject() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session(2)
        let store = f.appStore(sessions: [session])
        let backend = switchableBackend(store)
        let made = try #require(reply(await create(store, ProjectWriteRequest(name: "Captured", rootPath: f.root.path, layout: .fromSession(nil), callerSessionID: session.id, shared: true))))
        let saved = try #require(store.projectStore.project(named: "Captured"))
        #expect(saved.isShared && saved.layout.paneCount == 2)
        #expect(backend.published.last?.id == saved.id)
        #expect(made.shared == true)
    }

    @Test func createWithoutSharedStaysLocal() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let backend = switchableBackend(store)
        let made = try #require(reply(await create(store, ProjectWriteRequest(name: "Demo", rootPath: f.root.path))))
        #expect(store.projectStore.project(named: "Demo")?.isShared == false)
        #expect(backend.published.isEmpty)
        #expect(made.shared == false)
    }

    @Test func editSharedSharesAStoredLocalProject() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let backend = switchableBackend(store)
        let local = f.project(name: "Demo", background: nil)
        try store.projectStore.upsert(local)
        #expect(backend.published.isEmpty)
        let edited = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Demo", shared: true))))
        #expect(store.projectStore.project(named: "Demo")?.isShared == true)
        #expect(backend.published.map(\.id) == [local.id])
        #expect(edited.shared == true)
    }

    @Test func editNoSharedWithdrawsASharedProject() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let backend = switchableBackend(store)
        var shared = f.project(name: "Demo", background: nil)
        shared.isShared = true
        try store.projectStore.upsert(shared)
        #expect(backend.withdrawn.isEmpty)
        let edited = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Demo", shared: false))))
        #expect(store.projectStore.project(named: "Demo")?.isShared == false)
        #expect(backend.withdrawn == [shared.id])
        #expect(edited.shared == false)
    }

    @Test func editWithoutSharedKeepsTheStoredValue() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let backend = switchableBackend(store)
        var shared = f.project(name: "Demo", background: nil)
        shared.isShared = true
        try store.projectStore.upsert(shared)
        let edited = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Demo", color: "red"))))
        let saved = try #require(store.projectStore.project(named: "Demo"))
        #expect(saved.isShared && saved.color == .red)
        #expect(backend.withdrawn.isEmpty)
        #expect(edited.shared == true)
    }

    @Test func createWithSharedOverTheICloudQuotaFailsAndSavesNothing() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let backend = switchableBackend(store)
        try store.projectStore.upsert(f.project(name: "Other", background: nil))
        let before = try Data(contentsOf: f.projectsFile)
        let refusal = ProjectSyncError.quotaExceeded(reason: .totalTooLarge)
        backend.refusal = refusal
        let message = failure(await create(store, ProjectWriteRequest(name: "Demo", rootPath: f.root.path, shared: true)))
        #expect(message == refusal.localizedDescription)
        #expect(store.projectStore.project(named: "Demo") == nil)
        #expect(try Data(contentsOf: f.projectsFile) == before)
    }

    @Test func editSharedOverTheICloudQuotaLeavesTheProjectLocal() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let backend = switchableBackend(store)
        try store.projectStore.upsert(f.project(name: "Demo", background: nil))
        let before = try Data(contentsOf: f.projectsFile)
        let refusal = ProjectSyncError.quotaExceeded(reason: .totalTooLarge)
        backend.refusal = refusal
        let message = failure(await store.editProjectForXPC(ProjectWriteRequest(target: "Demo", shared: true)))
        #expect(message == refusal.localizedDescription)
        #expect(store.projectStore.project(named: "Demo")?.isShared == false)
        #expect(try Data(contentsOf: f.projectsFile) == before)
    }

    @Test func fromSessionCapturesTheCallersSession() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session(2)
        let store = f.appStore(sessions: [session])
        let made = try #require(reply(await create(store, ProjectWriteRequest(name: "Captured", rootPath: f.root.path, layout: .fromSession(nil), callerSessionID: session.id))))
        #expect(made.paneCount == 2)
        #expect(store.projectStore.project(named: "Captured")?.approvedCommandsHash == nil)
    }

    @Test func cliProjectCreateFromSessionCarriesSessionSymbol() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        session.sessionSymbolName = "leaf.fill"
        let store = f.appStore(sessions: [session])
        _ = try #require(reply(await create(store, ProjectWriteRequest(name: "Leafy", rootPath: f.root.path, layout: .fromSession(nil), callerSessionID: session.id))))
        let saved = try #require(store.projectStore.project(named: "Leafy"))
        #expect(saved.customSymbolName == "leaf.fill")
    }

    @Test func fromSessionWithAnUnknownIDFails() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore(sessions: [f.session()])
        let message = failure(await create(store, ProjectWriteRequest(name: "A", rootPath: f.root.path, layout: .fromSession(UUID()))))
        #expect(message == "unknown session id")
    }

    @Test func createFromSessionLinksTheCapturedSession() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session(2)
        let store = f.appStore(sessions: [session])
        let paneIDs = session.tree.allPanes.map(\.id)
        #expect(session.projectID == nil && session.title == "Website")
        let made = try #require(reply(await create(store, ProjectWriteRequest(name: "Captured", rootPath: f.root.path, layout: .fromSession(nil), callerSessionID: session.id))))
        #expect(session.projectID == made.id)
        #expect(session.title == "Captured" && session.titleOverride)
        #expect(session.tree.allPanes.map(\.id) == paneIDs)
    }

    @Test func editFromSessionLinksTheCapturedSession() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let stored = f.project(name: "Rich", background: nil)
        try store.projectStore.upsert(stored)
        #expect(session.projectID == nil)
        _ = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Rich", layout: .fromSession(session.id)))))
        #expect(session.projectID == stored.id)
        #expect(session.title == "Rich")
    }

    /// In Batty Beta, where the image of a Shared Project's whole background syncs.
    @Test func aColorAloneKeepsAWaitingSharedImage() async throws {
        let w = try SharedImageWorld()
        let digest = String(repeating: "c", count: 64)
        let id = w.receive(digest: digest)
        let store = w.appStore
        _ = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: id.uuidString, color: "red"))))
        _ = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: id.uuidString, terminalOpacityPercent: 40))))
        let saved = try #require(store.projectStore.project(id: id))
        #expect(saved.color == .red && saved.background == projectBackgroundValue(path: nil).withTerminalOpacity(0.4))
        #expect(saved.sharedImage == .named(digest: digest, name: "Harbor"))
        guard case .record(let record)? = w.backend.snapshot()[id] else { throw ProjectWriteError("not published") }
        #expect(record.background?.image == .named(digest: digest, name: "Harbor"))
        _ = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: id.uuidString, background: ProjectWriteRequest.BackgroundChoice.none))))
        #expect(store.projectStore.project(id: id)?.sharedImage == nil && store.projectStore.project(id: id)?.background == nil)
    }

    // MARK: - From a Session older than the Project

    private static let old = [ProjectTab(title: "build", workingDirectory: "api", startupCommand: "make"), ProjectTab(title: "shell", workingDirectory: "web")]
    private static let added = [ProjectTab(title: "server", workingDirectory: "web"), ProjectTab(title: "logs", workingDirectory: "api")]

    /// An open Session of "Rich", whose Project then got a Git Status Pane and
    /// two Tabs.
    private func olderSession(_ f: ProjectBackgroundFixture, _ store: AppStateStore) throws -> SessionRuntime {
        for folder in ["api", "web"] {
            try FileManager.default.createDirectory(at: f.root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        var project = f.project(name: "Rich", background: nil, layout: ProjectLayout(root: .pane(.terminal(tabs: Self.old))))
        try store.projectStore.upsert(project)
        let session = try store.openProject(id: project.id, mode: .openNew, contentFactory: { _ in nil }).session
        project.layout = ProjectLayout(
            root: .split(direction: .vertical, children: [.pane(.terminal(tabs: Self.old + Self.added)), .pane(ProjectPane(kind: .gitStatus))]),
            splitFractions: [[0.8, 0.2]])
        try store.projectStore.upsert(project)
        return session
    }

    private func edit(_ store: AppStateStore, from session: SessionRuntime) async -> CLIOutcome<ProjectWriteReply> {
        await store.editProjectForXPC(ProjectWriteRequest(target: "Rich", layout: .fromSession(session.id)))
    }

    @Test func fromSessionKeepsStoredChangesAndSaysSo() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let session = try olderSession(f, store)
        session.tree.allPanes[0].tabs[1].titleOverride = "mine"
        let made = try #require(reply(await edit(store, from: session)))
        #expect(made.warnings == ["layout: kept 1 Pane (Git Status) and 2 Tabs that were added to the Project after this Session was opened"])
        let saved = try #require(store.projectStore.project(named: "Rich"))
        #expect(saved.layout.panes.map(\.kind) == [.terminal, .gitStatus])
        #expect(saved.layout.panes[0].tabs == [Self.old[0], ProjectTab(title: "mine", workingDirectory: "web")] + Self.added)
        #expect(saved.layout.splitFractions == [[0.8, 0.2]])
        #expect(reply(await edit(store, from: session)) != nil, "a second edit has nothing in conflict")
        #expect(store.projectStore.project(named: "Rich")?.layout == saved.layout)
    }

    @Test func fromSessionRefusesAConflictAndSavesNothing() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let session = try olderSession(f, store)
        session.tree.allPanes[0].removeTab(id: session.tree.allPanes[0].tabs[1].id)
        let before = try Data(contentsOf: f.projectsFile)
        let message = try #require(failure(await edit(store, from: session)))
        #expect(message.hasPrefix("layout: the Project and this Session were both changed since it was opened, so nothing was saved; saving would remove 1 Pane (Git Status) and 3 Tabs."))
        #expect(message.contains("--layout"))
        #expect(try Data(contentsOf: f.projectsFile) == before)
        #expect(session.projectBase?.project.layout.tabCount == 2, "the next edit is refused too")
    }

    /// The Session followed the command typed in the editor, so only its new
    /// folder is an edit.
    @Test func fromSessionTakesAFolderChangedAfterACommandWasAdded() async throws {
        for title in ["one", nil] {
            let f = try ProjectBackgroundFixture()
            let store = f.appStore()
            try FileManager.default.createDirectory(at: f.root.appendingPathComponent("web"), withIntermediateDirectories: true)
            let project = f.project(name: "Rich", background: nil, layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(title: title), ProjectTab()]))))
            try store.projectStore.upsert(project)
            let session = try store.openProject(id: project.id, mode: .openNew, contentFactory: { _ in nil }).session
            let editor = ProjectEditorViewModel(store: store.projectStore, initialSelection: project.id, folders: .allPresent())
            ProjectEditorWindowController.connectSaves(of: editor, to: store)
            editor.setTabCommand(0, "claude")
            #expect(editor.save() != nil)
            session.tree.allPanes[0].tabs[0].applyReportedWorkingDirectory(f.root.appendingPathComponent("web").path)

            let made = try #require(reply(await edit(store, from: session)))
            #expect(made.warnings.isEmpty)
            #expect(store.projectStore.project(id: project.id)?.layout.panes[0].tabs == [ProjectTab(title: title, workingDirectory: "web", startupCommand: "claude"), ProjectTab()])
        }
    }

    /// `--startup-command` counts Tabs, and the caller counts the Session's.
    @Test func fromSessionRefusesCommandsForTabsThatMovedMeanwhile() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let session = try olderSession(f, store)
        var project = try #require(store.projectStore.project(named: "Rich"))
        let theirs = ProjectTab(title: "server", workingDirectory: "web", startupCommand: "serve")
        project.layout = ProjectLayout(root: .pane(.terminal(tabs: [theirs] + Self.old)))
        try store.projectStore.upsert(project)
        let before = try Data(contentsOf: f.projectsFile)
        func edit(_ commands: [String]) async -> CLIOutcome<ProjectWriteReply> {
            await store.editProjectForXPC(ProjectWriteRequest(target: "Rich", layout: .fromSession(session.id), startupCommands: commands))
        }
        let message = try #require(failure(await edit(["make all"])))
        #expect(message.hasPrefix("startup-commands: the Project's Tabs were changed"))
        #expect(try Data(contentsOf: f.projectsFile) == before)

        project.layout = ProjectLayout(root: .pane(.terminal(tabs: Self.old + [theirs])))
        try store.projectStore.upsert(project)
        #expect(reply(await edit(["make all"])) != nil, "the first Tab is the same one in both")
        #expect(store.projectStore.project(named: "Rich")?.layout.panes[0].tabs.map(\.startupCommand) == ["make all", nil, "serve"])
        #expect(failure(await edit(["make all", "htop", "top"])) != nil, "the third Tab isn't the Session's")
    }

    /// The Session's two Tabs that look alike make the saved layout a merged
    /// one, which must not hide that a command goes.
    @Test func fromSessionNamesALostCommandInAMergedLayoutToo() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let session = try olderSession(f, store)
        var project = try #require(store.projectStore.project(named: "Rich"))
        project.layout = ProjectLayout(root: .pane(.terminal(tabs: [Self.old[0], ProjectTab(title: "renamed", workingDirectory: "web")])))
        try store.projectStore.upsert(project)
        let pane = session.tree.allPanes[0]
        for _ in 0..<2 { pane.tabs.append(TabRuntime(workingDirectory: f.root.path, hostBridgeFactory: .disabled)) }
        pane.removeTab(id: pane.tabs[0].id)
        for tab in pane.tabs { tab.startupCommandRecord = .sure }

        let made = try #require(reply(await edit(store, from: session)))
        #expect(made.warnings.contains { $0.hasPrefix("startup-commands: no Tab has the startup command that was saved for Pane 1") })
        #expect(store.projectStore.project(named: "Rich")?.layout.panes[0].tabs.map(\.title) == ["renamed", nil, nil])
    }

    @Test func fromSessionWithoutABaseRefusesALoss() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let session = try olderSession(f, store)
        session.projectBase = nil
        let before = try Data(contentsOf: f.projectsFile)
        let message = try #require(failure(await edit(store, from: session)))
        #expect(message.contains("can't tell whether the Project or this Session is newer"))
        #expect(message.contains("1 Pane (Git Status) and 2 Tabs"))
        #expect(try Data(contentsOf: f.projectsFile) == before)
    }

    @Test func fromAnotherSessionReplacesAsBefore() async throws {
        let f = try ProjectBackgroundFixture()
        let other = f.session()
        let store = f.appStore(sessions: [other])
        _ = try olderSession(f, store)
        let made = try #require(reply(await edit(store, from: other)))
        #expect(made.paneCount == 1 && made.tabCount == 1)
        #expect(!made.warnings.contains { $0.hasPrefix("layout:") })
        #expect(other.projectBase?.project.layout.tabCount == 1)
    }

    @Test func fromSessionBackgroundWithoutOpacitySavesThirtyPercent() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        session.setBackgroundOverride(TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.8))
        let store = f.appStore(sessions: [session])
        let file = f.base.appendingPathComponent("local.png")
        try BackgroundTestImage.encoded(width: 128).write(to: file)
        _ = try #require(reply(await create(store, ProjectWriteRequest(
            name: "Thirty", rootPath: f.root.path, layout: .fromSession(session.id), background: .file(file.path)))))
        let saved = try #require(store.projectStore.project(named: "Thirty")?.background)
        #expect(saved.imageOpacity == 0.3)
        #expect(saved.terminalOpacity == 0.8)
    }

    @Test func explicitOpacityWinsOverTheAgentDefault() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        session.setBackgroundOverride(TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.8))
        let store = f.appStore(sessions: [session])
        let file = f.base.appendingPathComponent("local.png")
        try BackgroundTestImage.encoded(width: 128).write(to: file)
        _ = try #require(reply(await create(store, ProjectWriteRequest(
            name: "Explicit", rootPath: f.root.path, layout: .fromSession(session.id), background: .file(file.path), imageOpacityPercent: 55))))
        #expect(store.projectStore.project(named: "Explicit")?.background?.imageOpacity == 0.55)
    }

    @Test func fromSessionAppliesTheAgentsChoicesToTheLiveSession() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let window = try #require(store.windowOwning(sessionID: session.id))
        window.setSessionColor(id: session.id, to: SessionColor.pink.rawValue)
        let file = f.base.appendingPathComponent("local.png")
        try BackgroundTestImage.encoded(width: 128).write(to: file)
        let made = try #require(reply(await create(store, ProjectWriteRequest(
            name: "Agent", rootPath: f.root.path, colorHex: "#1E90FF", symbolName: "airplane.departure",
            layout: .fromSession(session.id), background: .file(file.path)))))
        let saved = try #require(store.projectStore.project(id: made.id))
        #expect(saved.color != .pink)
        #expect(session.projectSymbolName == "airplane.departure")
        #expect(session.colorIndex == saved.color.rawValue)
        #expect(session.backgroundOverride?.imageOpacity == 0.3)
        #expect(session.backgroundOverride?.imagePath?.hasPrefix(f.projectFolder.path) == true)
        #expect(made.warnings.isEmpty)
    }

    @Test func unknownSymbolNameSavesWithAWarning() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let made = try #require(reply(await create(store, ProjectWriteRequest(name: "Typo", rootPath: f.root.path, symbolName: "not.a.real.symbol.xyz"))))
        #expect(made.warnings.contains { $0.hasPrefix("symbol-name:") && $0.contains("not.a.real.symbol.xyz") })
        #expect(store.projectStore.project(named: "Typo")?.customSymbolName == "not.a.real.symbol.xyz")
    }
}

@MainActor
struct BackgroundListXPCTests {
    private func reply(_ outcome: CLIOutcome<BackgroundListReply>) -> BackgroundListReply? {
        if case .success(let reply) = outcome { return reply }
        if case .failure(let message) = outcome { Issue.record("failed: \(message)") }
        return nil
    }

    private func failure(_ outcome: CLIOutcome<BackgroundListReply>) -> String? {
        if case .failure(let message) = outcome { return message }
        return nil
    }

    @Test func listsHostedImagesWithTheFullURLAsID() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let store = f.appStore()
        let list = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest())))
        let hosted = list.images.filter { $0.source == .hosted }
        #expect(hosted.count == 2)
        #expect(hosted.allSatisfy { $0.id == $0.fullURL && $0.catalogURL == BackgroundCatalog.builtInURL.absoluteString })
        #expect(hosted.first?.id == HostedCatalogFixture.imageURL.absoluteString)
        #expect(hosted.first?.set == HostedCatalogFixture.setName && hosted.first?.title == HostedCatalogFixture.title)
    }

    /// One set, **Sea**, whose first image has a description and a title with a line break.
    private func serveDescribed(_ f: ProjectBackgroundFixture) {
        let catalog: [String: Any] = ["sets": [["name": "Sea", "images": [
            ["title": "Harbor\nat Night", "full": "a.png", "thumbnail": "a-thumb.png", "description": "Dark harbor.\nCalm."],
            ["title": "Waves", "full": "b.png", "thumbnail": "b-thumb.png"],
        ]]]]
        SettingsPreference.markBackgroundCatalogsBrowsed(defaults: f.testDefaults.defaults)
        f.catalogFetcher.set(.ok(CatalogJSON.data(catalog)), for: BackgroundCatalog.builtInURL)
    }

    @Test func listsTheDescriptionOfAHostedImage() async throws {
        let f = try ProjectBackgroundFixture()
        serveDescribed(f)
        let store = f.appStore()
        let list = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest(set: "sea"))))
        #expect(list.images.map(\.description) == ["Dark harbor. Calm.", nil])
    }

    @Test func myImagesHaveNoDescription() async throws {
        let f = try ProjectBackgroundFixture()
        serveDescribed(f)
        let store = f.appStore()
        _ = try await f.copy(in: f.appWideFolder, width: 300)
        let list = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest())))
        let mine = try #require(list.images.first { $0.source == .myImages })
        #expect(mine.description == nil)
        #expect(list.images.contains { $0.description != nil })
    }

    @Test func theNoteComesOnlyWithHostedImages() async throws {
        let f = try ProjectBackgroundFixture()
        serveDescribed(f)
        let store = f.appStore()
        _ = try await f.copy(in: f.appWideFolder, width: 300)
        let all = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest())))
        #expect(all.note == BackgroundListReply.authorsNote)
        let mine = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest(set: "my images"))))
        #expect(!mine.images.isEmpty && mine.note == nil)
    }

    @Test func aCleanedTitleFromTheListFindsItsImage() async throws {
        let f = try ProjectBackgroundFixture()
        serveDescribed(f)
        let store = f.appStore()
        let list = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest(set: "Sea\n"))))
        let listed = try #require(list.images.first)
        #expect(listed.title == "Harbor at Night")
        for title in [listed.title, "Harbor\nat Night"] {
            guard case .success(let image) = store.backgroundImages.hosted.hostedImage(set: "Sea", title: title) else {
                Issue.record("not found: \(title)")
                continue
            }
            #expect(image.full.absoluteString == listed.id)
        }
    }

    @Test func marksDownloadedImages() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let store = f.appStore()
        let list = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest())))
        #expect(list.images.allSatisfy { !$0.downloaded })
        let hosted = store.backgroundImages.hosted
        guard case .success(let image) = hosted.hostedImage(id: HostedCatalogFixture.imageURL.absoluteString) else { Issue.record("no image"); return }
        #expect(await hosted.select(image).value != nil)
        let after = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest())))
        #expect(after.images.first { $0.id == HostedCatalogFixture.imageURL.absoluteString }?.downloaded == true)
    }

    @Test func listsMyImagesByDigestWithNoPath() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let source = try await f.copy(in: f.appWideFolder, width: 300)
        let digest = try #require(TerminalBackgroundImageImporter.digest(ofPath: source))
        let list = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest(set: "my images"))))
        let mine = try #require(list.images.first)
        #expect(mine.source == .myImages && mine.id == digest && mine.digest == digest && mine.set == "My Images")
        #expect(mine.fullURL == nil && mine.thumbnailURL == nil)
        let json = String(decoding: try JSONEncoder().encode(list), as: UTF8.self)
        #expect(!json.contains(f.base.lastPathComponent))
    }

    @Test func myImagesFilterDropsTheUnloadedCatalogWarning() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        _ = try await f.copy(in: f.appWideFolder, width: 300)
        let all = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest())))
        #expect(all.warnings.contains { $0.contains("hasn't been loaded yet") })
        let mine = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest(set: "my images"))))
        #expect(mine.images.count == 1 && mine.images.first?.source == .myImages)
        #expect(mine.warnings.isEmpty)
    }

    @Test func setFilterIsCaseInsensitiveAndExact() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let store = f.appStore()
        let list = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest(set: "SET ONE"))))
        #expect(list.images.count == 2)
        #expect(failure(await store.backgroundListForXPC(BackgroundListRequest(set: "Set"))) != nil)
    }

    @Test func unknownSetFailsListingNames() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let store = f.appStore()
        let message = failure(await store.backgroundListForXPC(BackgroundListRequest(set: "Nope")))
        #expect(message == "no Background Set named \"Nope\"; sets: Set one")
    }

    @Test func offlineCatalogListsCacheWithAWarning() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let store = f.appStore()
        let hosted = store.backgroundImages.hosted
        await hosted.browseAppeared()
        f.catalogFetcher.set(.failure(.unreachable), for: HostedCatalogFixture.catalogURL)
        await hosted.refresh(HostedCatalogFixture.catalogURL)
        let list = try #require(reply(await store.backgroundListForXPC(BackgroundListRequest())))
        #expect(list.images.count == 2)
        #expect(list.warnings.contains { $0.contains("batty.sstools.co") })
    }

    @Test func noCacheAndNoImagesFails() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        let message = failure(await store.backgroundListForXPC(BackgroundListRequest()))
        #expect(message?.contains("open Background Sets") == true)
    }

    @Test func listingNeverMarksTheCatalogsBrowsed() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f, browsed: false)
        let store = f.appStore()
        _ = await store.backgroundListForXPC(BackgroundListRequest())
        #expect(!store.backgroundImages.hosted.hasBrowsed)
        #expect(!f.catalogFetcher.requestedURLs.contains(HostedCatalogFixture.catalogURL))
    }
}

@MainActor
struct ProjectLayoutMappingTests {
    private func map(_ doc: ProjectLayoutDocument) throws(ProjectLayoutMappingError) -> ProjectLayout {
        try doc.makeLayout(images: [:], flags: FeatureFlags(sharedProjectImages: false))
    }

    private func error(_ doc: ProjectLayoutDocument) -> ProjectLayoutMappingError? {
        do { _ = try map(doc); return nil } catch { return error }
    }

    @Test func presetSlotsFillInOrder() throws {
        let layout = try map(.init(preset: "threeColumns", panes: [.init(kind: "terminal"), .init(kind: "git-status"), .init(kind: "system-metrics")]))
        #expect(layout.panes.map(\.kind) == [.terminal, .gitStatus, .systemMetrics])
        #expect(layout.preset == .threeColumns)
        #expect(try map(.init(preset: "twoByTwoGrid")).paneCount == 4)
    }

    @Test func paneCountMismatchNamesTheExpectedCount() {
        #expect(error(.init(preset: "mainLeftTwoRight", panes: [.init(kind: "terminal"), .init(kind: "terminal")]))?.message == "panes: mainLeftTwoRight has 3 Panes; got 2")
    }

    @Test func unknownPresetListsTheNames() {
        #expect(error(.init(preset: "fourColumns"))?.message.contains("twoByTwoGrid") == true)
    }

    @Test func rootTreeKeepsSlotOrder() throws {
        let layout = try map(.init(root: .split(direction: "vertical", children: [
            .split(direction: "horizontal", children: [.pane(.init(kind: "git-status")), .pane(.init(kind: "terminal"))]),
            .pane(.init(kind: "process-status")),
        ])))
        #expect(layout.panes.map(\.kind) == [.gitStatus, .terminal, .processStatus])
        #expect(layout.preset == nil)
    }

    @Test func tabsOnANonTerminalPaneFail() {
        #expect(error(.init(preset: "singlePane", panes: [.init(kind: "git-status", tabs: [.init()])]))?.path == "panes[0].tabs")
    }

    @Test func twoImageSourcesFail() {
        let doc = ProjectLayoutDocument(preset: "singlePane", panes: [.init(kind: "terminal", background: .init(id: "x", digest: "y"))])
        #expect(error(doc)?.path == "panes[0].background")
    }

    @Test func opacityOutOfRangeFails() {
        let doc = ProjectLayoutDocument(preset: "singlePane", panes: [.init(kind: "terminal", background: .init(digest: "y", opacity: 150))])
        #expect(error(doc)?.path == "panes[0].background.opacity")
    }

    @Test func focusedPaneOutOfRangeFails() {
        #expect(error(.init(preset: "horizontalSplit", focusedPane: 2))?.path == "focusedPane")
    }
}

@MainActor
struct ProjectWriteBuilderTests {
    private let base = Project(name: "P", rootPath: "/tmp", theme: ThemePair(dark: "D", light: "L"))

    private func apply(_ request: ProjectWriteRequest, to project: Project? = nil, imagePath: String?? = nil) throws(ProjectWriteError) -> Project {
        try ProjectWriteBuilder.apply(request, to: project ?? base, imagePath: imagePath)
    }

    @Test func themeSetsBothSlots() throws {
        #expect(try apply(ProjectWriteRequest(themeDark: "X", themeLight: "X")).theme == ThemePair(dark: "X", light: "X"))
    }

    @Test func themeDarkAndLightSetOne() throws {
        #expect(try apply(ProjectWriteRequest(themeDark: "X")).theme == ThemePair(dark: "X", light: "L"))
        #expect(try apply(ProjectWriteRequest(themeLight: "Y")).theme == ThemePair(dark: "D", light: "Y"))
    }

    @Test func clearThemeRemovesIt() throws {
        #expect(try apply(ProjectWriteRequest(clearTheme: true)).theme == nil)
    }

    @Test func badHexFails() {
        #expect(throws: ProjectWriteError.self) { try apply(ProjectWriteRequest(colorHex: "#12345")) }
    }

    @Test func unknownSymbolFails() {
        #expect(throws: ProjectWriteError.self) { try apply(ProjectWriteRequest(symbol: "rocket")) }
    }

    @Test func replacingAnImageKeepsItsOpacity() throws {
        var project = base
        project.background = TerminalBackgroundSettings(imagePath: "/a/old.png", imageOpacity: 0.4)
        let result = try apply(ProjectWriteRequest(), to: project, imagePath: .some("/a/new.png"))
        #expect(result.background?.imagePath == "/a/new.png" && result.background?.imageOpacity == 0.4)
    }

    @Test func firstImageGetsThirtyPercent() throws {
        let result = try apply(ProjectWriteRequest(), imagePath: .some("/a/new.png"))
        #expect(result.background?.imageOpacity == TerminalBackgroundSettings.cliFirstImageOpacity)
        #expect(result.background?.terminalOpacity == 1)
    }

    @Test func aFirstImageKeepsTheBasesTerminalOpacity() throws {
        var project = base
        project.background = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.7)
        let result = try apply(ProjectWriteRequest(), to: project, imagePath: .some("/a/new.png"))
        #expect(result.background?.imageOpacity == 0.3)
        #expect(result.background?.terminalOpacity == 0.7)
    }
}

/// `batty project create` and `edit` with a folder that doesn't answer (#1109).
@MainActor
struct ProjectWriteFolderTests {
    private let held = HeldFolders()

    private func store(_ defaults: TestDefaults, _ base: URL) -> AppStateStore {
        AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero), localFolders: held.folders, preferences: defaults.defaults,
            projectsFileURL: base.appendingPathComponent("projects.json"))
    }

    private func message(_ outcome: CLIOutcome<ProjectWriteReply>) -> String? {
        if case .failure(let message) = outcome { return message }
        return nil
    }

    @Test func aHeldFolderIsAWarning() async throws {
        let defaults = TestDefaults()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-write-folders-\(UUID().uuidString)")
        defer {
            held.disk.releaseAll()
            defaults.tearDown()
            try? FileManager.default.removeItem(at: base)
        }
        let store = store(defaults, base)
        held.disk.hold("/Volumes/Dead")
        let made = Task { await store.createProjectForXPC(ProjectWriteRequest(name: "Demo", rootPath: "/Volumes/Dead/app")) }
        #expect(await held.disk.started.next() == "/Volumes/Dead/app")
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.advance(by: .seconds(3))
        guard case .success(let reply) = await made.value else {
            Issue.record("the Project wasn't saved")
            return
        }
        #expect(reply.warnings.contains { $0.contains("isn't answering") })
        #expect(store.projectStore.project(named: "Demo")?.rootPath == "/Volumes/Dead/app")
        #expect(!held.disk.touchedTheMainThread)
    }

    @Test func aChangeMadeWhileTheFolderIsAskedAboutIsKept() async throws {
        let defaults = TestDefaults()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-write-folders-\(UUID().uuidString)")
        defer {
            held.disk.releaseAll()
            defaults.tearDown()
            try? FileManager.default.removeItem(at: base)
        }
        let store = store(defaults, base)
        held.disk.addFolder("/Users/test/app")
        held.disk.hold("/Users/test/app")
        let made = Task { await store.createProjectForXPC(ProjectWriteRequest(name: "Demo", rootPath: "/Users/test/app")) }
        #expect(await held.disk.started.next() == "/Users/test/app")
        var saved = try #require(store.projectStore.project(named: "Demo"), "saved before the folder answers")
        saved.color = .pink
        try store.projectStore.upsert(saved)
        held.disk.releaseAll()
        #expect(message(await made.value) == nil)
        #expect(store.projectStore.projects.map(\.color) == [.pink])
    }
}
