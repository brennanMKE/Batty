// BackgroundApplyXPCTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct BackgroundApplyXPCTests {
    private func apply(_ store: AppStateStore, _ level: BackgroundApplyRequest.Level, _ source: ProjectWriteRequest.BackgroundChoice?, opacity: Int? = nil, terminal: Int? = nil) async -> CLIOutcome<BackgroundApplyReply> {
        await store.backgroundApplyForXPC(BackgroundApplyRequest(level: level, source: source, imageOpacityPercent: opacity, terminalOpacityPercent: terminal))
    }

    private func file(_ f: ProjectBackgroundFixture, width: Int = 128) throws -> String {
        let file = f.base.appendingPathComponent("local-\(width).png")
        try BackgroundTestImage.encoded(width: width).write(to: file)
        return file.path
    }

    @Test func appliesAHostedImageToTheSession() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let reply = try #require(EditVerbsTestSupport.reply(await apply(store, .session(session.id), .hostedID(HostedCatalogFixture.imageURL.absoluteString))))
        let path = try #require(session.backgroundOverride?.imagePath)
        #expect(path.hasPrefix(f.paneFolder.path))
        #expect(session.backgroundOverride?.imageOpacity == TerminalBackgroundSettings.cliFirstImageOpacity)
        #expect(reply.level == "session" && reply.imageOpacityPercent == 30 && !reply.followsNextLevel)
    }

    @Test func appliesAFileToATab() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let tab = session.tree.allPanes[0].tabs[0]
        _ = EditVerbsTestSupport.reply(await apply(store, .tab(tab.id), .file(try file(f)), opacity: 40))
        #expect(tab.backgroundOverride?.imagePath?.hasPrefix(f.paneFolder.path) == true)
        #expect(tab.backgroundOverride?.imageOpacity == 0.4)
        #expect(session.backgroundOverride == nil)
    }

    @Test func appliesAMyImageByDigestToAPane() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let source = try await f.copy(in: f.appWideFolder, width: 300)
        let digest = try #require(TerminalBackgroundImageImporter.digest(ofPath: source))
        let pane = session.tree.allPanes[0]
        _ = EditVerbsTestSupport.reply(await apply(store, .pane(pane.id), .myImage(digest: digest)))
        let path = try #require(pane.backgroundOverride?.imagePath)
        #expect(TerminalBackgroundImageImporter.digest(ofPath: path) == digest)
    }

    @Test func paneApplyClearsTabsOwnValues() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let pane = session.tree.allPanes[0]
        pane.tabs[0].setBackgroundOverride(TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.5))
        _ = EditVerbsTestSupport.reply(await apply(store, .pane(pane.id), .file(try file(f))))
        #expect(pane.backgroundOverride != nil)
        #expect(pane.tabs[0].backgroundOverride == nil)
    }

    @Test func noneReturnsTheLevelToFollowing() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        session.setBackgroundOverride(TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.5))
        let reply = EditVerbsTestSupport.reply(await apply(store, .session(session.id), ProjectWriteRequest.BackgroundChoice.none))
        #expect(session.backgroundOverride == nil)
        #expect(reply?.followsNextLevel == true)
    }

    @Test func opacityWithoutImageIsRejected() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        #expect(EditVerbsTestSupport.failure(await apply(store, .session(session.id), nil, opacity: 30)) == "opacity: --opacity needs an image")
        #expect(EditVerbsTestSupport.failure(await apply(store, .session(session.id), ProjectWriteRequest.BackgroundChoice.none, opacity: 30)) == "background: --none can't take an opacity")
    }

    @Test func opacityOnlyUpdatesTheCurrentImage() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        _ = await apply(store, .session(session.id), .file(try file(f)))
        let path = session.backgroundOverride?.imagePath
        _ = EditVerbsTestSupport.reply(await apply(store, .session(session.id), nil, opacity: 60, terminal: 80))
        #expect(session.backgroundOverride?.imagePath == path)
        #expect(session.backgroundOverride?.imageOpacity == 0.6)
        #expect(session.backgroundOverride?.terminalOpacity == 0.8)
    }

    @Test func replacingAnImageKeepsItsOpacity() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        _ = await apply(store, .session(session.id), .file(try file(f)), opacity: 55)
        _ = EditVerbsTestSupport.reply(await apply(store, .session(session.id), .file(try file(f, width: 200))))
        #expect(session.backgroundOverride?.imageOpacity == 0.55)
    }

    @Test func failedFetchChangesNothing() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f, image: false)
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let message = EditVerbsTestSupport.failure(await apply(store, .session(session.id), .hostedID(HostedCatalogFixture.imageURL.absoluteString)))
        #expect(message?.contains("couldn't download") == true)
        #expect(session.backgroundOverride == nil)
    }

    @Test func unknownHostedIDIsRefusedWithoutAFetch() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let message = EditVerbsTestSupport.failure(await apply(store, .session(session.id), .hostedID("https://example.invalid/evil.png")))
        #expect(message?.contains("no Background Sets image") == true)
        #expect(f.catalogFetcher.count(HostedCatalogFixture.imageURL) == 0)
    }

    @Test func nonTerminalPaneIsRejected() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let terminal = session.tree.allPanes[0]
        let metrics = try #require(session.tree.splitPane(id: terminal.id, direction: .horizontal, kind: .systemMetrics, isSessionSelected: true))
        #expect(EditVerbsTestSupport.failure(await apply(store, .pane(metrics.id), .file(try file(f)))) == "background apply needs a terminal Pane")
        #expect(EditVerbsTestSupport.failure(await apply(store, .pane(UUID()), .file(try file(f)))) == "unknown pane id")
    }

    @Test func neverTouchesTheProjectSeed() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        var project = f.project(background: nil)
        project.layout = projectLayout(pane: level(0.2, 0.9), tab: level(0.3, 0.8))
        let (session, _) = try openTwice(store, project)
        let pane = session.tree.allPanes[0]
        let tab = pane.tabs[0]
        let paneSeed = try #require(pane.projectBackgroundSeed)
        let tabSeed = try #require(tab.projectBackgroundSeed)
        _ = EditVerbsTestSupport.reply(await apply(store, .tab(tab.id), .file(try file(f))))
        _ = EditVerbsTestSupport.reply(await apply(store, .pane(pane.id), nil, terminal: 40))
        #expect(pane.projectBackgroundSeed == paneSeed)
        #expect(tab.projectBackgroundSeed == tabSeed)
        #expect(store.projectStore.projects.map(\.layout) == [project.layout])
    }

    @Test func cliAppliedTabBackgroundSurvivesAProjectSave() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        var project = f.project(background: nil)
        project.layout = projectLayout(tab: level(0.3, 0.8))
        let (first, second) = try openTwice(store, project)
        let tab = first.tree.allPanes[0].tabs[0]
        #expect(tab.projectBackgroundSeed != nil)
        _ = try #require(EditVerbsTestSupport.reply(await apply(store, .tab(tab.id), .file(try file(f)), opacity: 40)))
        let applied = try #require(tab.backgroundOverride)
        #expect(applied.imagePath?.hasPrefix(f.paneFolder.path) == true)

        var saved = project
        saved.layout = projectLayout(tab: level(0.6, 0.5))
        try store.projectStore.upsert(saved)
        store.applyProjectSave(previous: project, saved: saved, isDark: true)

        #expect(tab.backgroundOverride == applied)
        #expect(second.tree.allPanes[0].tabs[0].backgroundOverride == level(0.6, 0.5))
    }

    private func level(_ imageOpacity: Double, _ terminalOpacity: Double) -> TerminalBackgroundSettings {
        TerminalBackgroundSettings(imagePath: nil, fit: .contain, position: .topRight, imageOpacity: imageOpacity, terminalOpacity: terminalOpacity, opacityAffectsCells: true)
    }

    private func projectLayout(pane: TerminalBackgroundSettings? = nil, tab: TerminalBackgroundSettings?) -> ProjectLayout {
        ProjectLayout(root: .pane(ProjectPane(kind: .terminal, tabs: [ProjectTab(background: tab, image: nil)], background: pane)))
    }

    /// The Project opened twice, in the main Window and a second one, as `ProjectLiveApplyTests` does.
    private func openTwice(_ store: AppStateStore, _ project: Project) throws -> (SessionRuntime, SessionRuntime) {
        let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }
        try store.projectStore.upsert(project)
        let first = try store.openProject(id: project.id, mode: .openNew, contentFactory: noContent).session
        let window = store.openWindowRuntime(for: WindowID())
        let tree = try ProjectTreeBuilder.build(project: project, contentFactory: noContent, isSessionSelected: true)
        return (first, window.addProjectSession(project, tree: tree, background: project.background))
    }
}

@MainActor
struct AppXPCServiceEditVerbsTests {
    private let testDefaults = TestDefaults()

    @Test func malformedPayloadFailsForEveryVerb() async {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let verbs = [
            (XPCVerb.sessionRename, "session rename"), (XPCVerb.sessionSet, "session set"),
            (XPCVerb.tabRename, "tab rename"), (XPCVerb.tabClose, "tab close"),
            (XPCVerb.reminderList, "reminder list"), (XPCVerb.reminderCancel, "reminder cancel"),
            (XPCVerb.backgroundApply, "background apply"),
        ]
        for (verb, name) in verbs {
            let response = await AppXPCService.editVerbResponse(verb: verb, payload: Data("{".utf8), store: store)
            #expect(!response.ok)
            #expect(response.error == "malformed \(name) request")
        }
    }

    @Test func tabCloseRefusalStringsMatch() async throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let pane = store.sessions[0].tree.allPanes[0]
        let only = pane.tabs[0]
        func close(_ id: UUID) async throws -> XPCResponse {
            await AppXPCService.editVerbResponse(verb: XPCVerb.tabClose, payload: try JSONEncoder().encode(TabCloseRequest(tabID: id)), store: store)
        }
        #expect(try await close(only.id).error == "refusing to close the app's last tab")
        #expect(try await close(UUID()).error == "unknown tab id")
        let busy = pane.addTab()
        busy.needsConfirmCloseOverride = true
        #expect(try await close(busy.id).error == "tab is running a command; pass --force (MCP force: true) to end it and close")
    }
}
