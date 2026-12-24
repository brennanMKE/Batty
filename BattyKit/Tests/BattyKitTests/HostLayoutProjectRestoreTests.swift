// HostLayoutProjectRestoreTests.swift

import Foundation
import Testing
@testable import BattyKit

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

@MainActor
struct HostLayoutProjectRestoreTests {
    private let theme = ThemePair(dark: "Restore Dark", light: "Restore Light")

    private struct Opened {
        let store: AppStateStore
        let project: Project
        let session: SessionRuntime
        let snapshot: HostLayoutSnapshot
    }

    /// A Project Session whose Session, Pane and Tab each show their own
    /// image from the Project folder. The Pane and Tab values are set after
    /// the open, so they differ from what the Project gave them.
    private func openAndCapture(_ fixture: ProjectBackgroundFixture) async throws -> Opened {
        let sessionImage = try await fixture.copy(width: 256)
        let paneImage = try await fixture.copy(width: 300)
        let tabImage = try await fixture.copy(width: 320)
        let store = fixture.appStore()
        let project = Project(
            name: "Restored Project", rootPath: fixture.root.path, color: .teal, symbol: .hammer,
            background: projectBackgroundValue(path: sessionImage), theme: theme
        )
        try store.projectStore.upsert(project)
        let session = try store.openProject(id: project.id, mode: .openNew, contentFactory: noContent).session
        // A symbol name the Project itself would normalize away, set live.
        session.projectSymbolName = "star.fill"
        let pane = try #require(session.tree.allPanes.first)
        pane.restoreBackgroundOverride(secondBackgroundValue(path: paneImage))
        let tab = try #require(pane.tabs.first)
        tab.setBackgroundOverride(appWideBackgroundValue(path: tabImage))
        pane.projectBackgroundSeed = ProjectBackgroundSeed(slot: 0, tab: nil, value: secondBackgroundValue(path: paneImage))
        tab.projectBackgroundSeed = ProjectBackgroundSeed(slot: 0, tab: 0, value: appWideBackgroundValue(path: tabImage))

        #expect(session.projectSymbol == .hammer, "test setup: a non-default symbol")
        #expect(session.themeOverride == theme)
        #expect(session.backgroundOverride == projectBackgroundValue(path: sessionImage))
        let snapshot = HostLayoutSnapshot.capture(windows: store.windows) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)
        return Opened(store: store, project: project, session: session, snapshot: decoded)
    }

    private func restoredStore(_ fixture: ProjectBackgroundFixture, _ snapshot: HostLayoutSnapshot) -> AppStateStore {
        AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero),
            preferences: fixture.testDefaults.defaults,
            projectsFileURL: fixture.projectsFile,
            backgroundGate: .acceptingEveryImage(defaults: fixture.testDefaults.defaults),
            layoutSnapshot: snapshot
        )
    }

    private func session(_ id: UUID, in store: AppStateStore) throws -> SessionRuntime {
        try #require(store.windows.flatMap(\.sessions).first { $0.id == id })
    }

    @Test func projectSessionKeepsItsLinkAndLookAcrossARestore() async throws {
        let fixture = try ProjectBackgroundFixture()
        let opened = try await openAndCapture(fixture)
        let restored = restoredStore(fixture, opened.snapshot)
        let session = try session(opened.session.id, in: restored)

        #expect(session.projectID == opened.project.id)
        #expect(session.projectSymbol == opened.session.projectSymbol)
        #expect(session.projectSymbolName == opened.session.projectSymbolName)
        #expect(session.themeOverride == theme)
        #expect(session.backgroundOverride == opened.session.backgroundOverride)
        #expect(session.projectBackgroundImageProblem == nil)
        let livePane = try #require(opened.session.tree.allPanes.first)
        let pane = try #require(session.tree.allPanes.first)
        #expect(pane.backgroundOverride == livePane.backgroundOverride)
        #expect(pane.tabs.first?.backgroundOverride == livePane.tabs.first?.backgroundOverride)
        #expect(pane.projectBackgroundSeed == livePane.projectBackgroundSeed)
        #expect(pane.tabs.first?.projectBackgroundSeed == livePane.tabs.first?.projectBackgroundSeed)
        #expect(backgroundLines(try #require(pane.tabs.first)) == backgroundLines(try #require(livePane.tabs.first)))
        #expect(HostLayoutSnapshot.capture(windows: restored.windows) { _ in nil } == opened.snapshot)

        let focused = try restored.openProject(id: opened.project.id, mode: .focusExistingOrOpen, contentFactory: noContent)
        #expect(!focused.wasCreated, "the restored Session is the Project's Session")
        #expect(focused.session === session)
    }

    @Test func deletedProjectRestoresAPlainSessionWithItsLook() async throws {
        let fixture = try ProjectBackgroundFixture()
        let opened = try await openAndCapture(fixture)
        try opened.store.projectStore.delete(id: opened.project.id)
        let restored = restoredStore(fixture, opened.snapshot)
        let session = try session(opened.session.id, in: restored)

        #expect(session.projectID == nil)
        #expect(session.projectSymbol == nil)
        #expect(session.projectSymbolName == nil)
        #expect(session.themeOverride == theme)
        #expect(session.backgroundOverride == opened.session.backgroundOverride)
        let livePane = try #require(opened.session.tree.allPanes.first)
        let pane = try #require(session.tree.allPanes.first)
        #expect(pane.backgroundOverride == livePane.backgroundOverride)
        #expect(pane.tabs.first?.backgroundOverride == livePane.tabs.first?.backgroundOverride)
        #expect(pane.projectBackgroundSeed == nil)
        #expect(pane.tabs.first?.projectBackgroundSeed == nil)
        // Still the Project's name and color, also after another launch, until the user sets them.
        #expect(session.formerProjectLook == [.name, .color])
        let again = restoredStore(fixture, HostLayoutSnapshot.capture(windows: restored.windows) { _ in nil })
        let later = try self.session(opened.session.id, in: again)
        #expect(later.projectID == nil)
        #expect(later.formerProjectLook == [.name, .color])
        again.windows[0].clearSessionName(id: later.id)
        #expect(later.formerProjectLook == [.color])
    }

    /// A file that can't be decoded loads an empty list, and one that can't be
    /// read at all is `readFailed`; neither proves the Project was deleted.
    @Test(arguments: [false, true])
    func projectsFileNotFullyLoadedKeepsEveryLink(unreadable: Bool) async throws {
        let fixture = try ProjectBackgroundFixture()
        let opened = try await openAndCapture(fixture)
        try FileManager.default.removeItem(at: fixture.projectsFile)
        if unreadable {
            try FileManager.default.createDirectory(at: fixture.projectsFile, withIntermediateDirectories: false)
        } else {
            try Data("not json".utf8).write(to: fixture.projectsFile)
        }
        let restored = restoredStore(fixture, opened.snapshot)
        #expect(restored.projectStore.projects.isEmpty, "test setup: the list is empty")
        #expect((restored.projectStore.unreadableFilePath != nil) == unreadable)
        let session = try session(opened.session.id, in: restored)

        #expect(session.projectID == opened.project.id)
        #expect(session.projectSymbol == .hammer)
        #expect(session.projectSymbolName == "star.fill")
        let pane = try #require(session.tree.allPanes.first)
        #expect(pane.projectBackgroundSeed != nil)
        #expect(pane.projectBackgroundSeed == opened.session.tree.allPanes.first?.projectBackgroundSeed)
        #expect(pane.tabs.first?.projectBackgroundSeed == opened.session.tree.allPanes.first?.tabs.first?.projectBackgroundSeed)
    }

    @Test func restoreWithoutALinkedSessionLeavesTheProjectStoreUnbuilt() throws {
        let pane = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let plain = SessionRuntime(title: "Plain", tree: SplitTree(root: .leaf(pane)), colorIndex: 1)
        let window = WindowRuntime(sessions: [plain], bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))
        let snapshot = HostLayoutSnapshot.capture(windows: [window]) { _ in nil }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-restore-unbuilt-\(UUID().uuidString)", isDirectory: true)
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero),
            projectsFileURL: base.appendingPathComponent("projects.json"),
            layoutSnapshot: snapshot
        )
        #expect(store.windows.flatMap(\.sessions).map(\.id) == [plain.id], "test setup: the snapshot was restored")
        #expect(!store.projectStoreIsConstructed)
    }

    @Test func missingImageIsDroppedAndTheProjectSessionWaitsForIt() async throws {
        let fixture = try ProjectBackgroundFixture()
        let opened = try await openAndCapture(fixture)
        let sessionImage = try #require(opened.session.backgroundOverride?.imagePath)
        try fixture.removeFolder(of: sessionImage)
        let restored = restoredStore(fixture, opened.snapshot)
        let session = try session(opened.session.id, in: restored)

        #expect(session.projectID == opened.project.id)
        #expect(session.backgroundOverride == projectBackgroundValue(path: nil))
        #expect(session.projectBackgroundImageProblem == .missing)
        #expect(session.pendingProjectImage)
    }

    @Test func fileWithoutTheNewFieldsDecodesAndRestoresAsBefore() throws {
        let window = UUID(), sessionID = UUID(), paneID = UUID(), tabID = UUID()
        let json = """
        {"schema":1,"windows":[{"id":"\(window)","sessions":[{"id":"\(sessionID)","title":"Old","titleOverride":true,\
        "colorIndex":2,"colorOverride":true,"notificationsMuted":true,"isPaneListExpanded":true,"focusedPaneID":"\(paneID)",\
        "layout":{"pane":{"_0":{"id":"\(paneID)","isHidden":false,"activeTabID":"\(tabID)","tabs":[{"id":"\(tabID)","workingDirectory":"/tmp"}]}}}}],\
        "selectedSessionID":"\(sessionID)"}]}
        """
        let snapshot = try #require(HostLayoutSnapshot.decode(Data(json.utf8)))
        let stored = try #require(snapshot.windows.first?.sessions.first)
        #expect(stored.projectID == nil && stored.themeOverride == nil && stored.background == nil)

        let windows = HostLayoutRestorer.makeWindows(snapshot, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero)) { tab, _ in
            TabRuntime(id: tab.id, titleOverride: tab.titleOverride, workingDirectory: tab.workingDirectory, hostBridgeFactory: .disabled)
        }
        let session = try #require(windows.first?.sessions.first)
        #expect(session.id == sessionID && session.title == "Old" && session.titleOverride && session.colorIndex == 2 && session.colorOverride)
        #expect(session.notificationsMuted && session.isPaneListExpanded)
        #expect(session.tree.focusedPaneID == paneID)
        #expect(session.projectID == nil && session.projectSymbol == nil && session.themeOverride == nil && session.backgroundOverride == nil)
        let pane = try #require(session.tree.allPanes.first)
        #expect(pane.backgroundOverride == nil)
        #expect(pane.tabs.map(\.id) == [tabID])
        #expect(pane.tabs.first?.backgroundOverride == nil)
        #expect(pane.tabs.first?.workingDirectory == "/tmp")
    }

    @Test func plainSessionKeepsItsThemeAndBackgroundsAcrossARestore() throws {
        let pane = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled), TabRuntime(hostBridgeFactory: .disabled)])
        let session = SessionRuntime(title: "Plain", tree: SplitTree(root: .leaf(pane)), colorIndex: 1)
        session.themeOverride = theme
        session.setBackgroundOverride(projectBackgroundValue(path: "/tmp/session.png"))
        pane.restoreBackgroundOverride(secondBackgroundValue(path: nil))
        pane.tabs[1].setBackgroundOverride(appWideBackgroundValue(path: nil))
        let window = WindowRuntime(sessions: [session], bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))
        let snapshot = HostLayoutSnapshot.capture(windows: [window]) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)

        var themes: [ThemePair?] = []
        let rebuilt = HostLayoutRestorer.makeWindows(decoded, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero)) { tab, theme in
            themes.append(theme)
            return TabRuntime(id: tab.id, titleOverride: tab.titleOverride, workingDirectory: tab.workingDirectory, hostBridgeFactory: .disabled)
        }
        let restored = try #require(rebuilt.first?.sessions.first)
        #expect(themes == [theme, theme], "each Tab starts in the Session's Theme")
        #expect(restored.projectID == nil)
        #expect(restored.themeOverride == theme)
        #expect(restored.backgroundOverride == projectBackgroundValue(path: "/tmp/session.png"))
        let restoredPane = try #require(restored.tree.allPanes.first)
        #expect(restoredPane.backgroundOverride == secondBackgroundValue(path: nil))
        #expect(restoredPane.tabs.map(\.backgroundOverride) == [nil, appWideBackgroundValue(path: nil)])
        #expect(restoredPane.tabs.map(backgroundLines) == pane.tabs.map(backgroundLines))
        #expect(HostLayoutSnapshot.capture(windows: rebuilt) { _ in nil } == snapshot)
    }

    /// Opacity-only overrides, with no image at any level, come back whole.
    @Test func opacityOnlyOverridesSurviveARestore() throws {
        let paneOpacity = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.6)
        let tabOpacity = TerminalBackgroundSettings(imagePath: nil, imageOpacity: 0.3, terminalOpacity: 0.8, opacityAffectsCells: true)
        let sessionOpacity = TerminalBackgroundSettings(imagePath: nil, fit: .contain, imageOpacity: 0.5, terminalOpacity: 0.7)
        let paneOnly = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let withTab = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled), TabRuntime(hostBridgeFactory: .disabled)])
        let inherits = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let tree = SplitTree(root: .split(
            id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5),
            left: .leaf(paneOnly),
            right: .split(id: UUID(), direction: .vertical, ratio: SplitRatio(0.5), left: .leaf(withTab), right: .leaf(inherits))
        ))
        let session = SessionRuntime(title: "Opacity", tree: tree, colorIndex: 4)
        session.setBackgroundOverride(sessionOpacity)
        paneOnly.restoreBackgroundOverride(paneOpacity)
        withTab.tabs[1].setBackgroundOverride(tabOpacity)
        let window = WindowRuntime(sessions: [session], bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))
        let live = [paneOnly, withTab, inherits].map { $0.effectiveTerminalOpacity(appWide: 1) }
        #expect(live == [0.6, 0.7, 0.7], "test setup: non-default opacity at every level")

        let snapshot = HostLayoutSnapshot.capture(windows: [window]) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)
        let rebuilt = HostLayoutRestorer.makeWindows(decoded, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero)) { tab, _ in
            TabRuntime(id: tab.id, hostBridgeFactory: .disabled)
        }
        let restored = try #require(rebuilt.first?.sessions.first)
        let panes = restored.tree.allPanes
        #expect(restored.backgroundOverride == sessionOpacity)
        #expect(panes.map(\.backgroundOverride) == [paneOpacity, nil, nil])
        #expect(panes[1].tabs.map(\.backgroundOverride) == [nil, tabOpacity])
        let tab = try #require(panes[1].tabs.last?.backgroundOverride)
        #expect(tab.imageOpacity == 0.3 && tab.opacityAffectsCells && tab.imagePath == nil)
        #expect(panes.map { $0.effectiveTerminalOpacity(appWide: 1) } == live)
        #expect(panes.map { $0.tabs.map(backgroundLines) } == [paneOnly, withTab, inherits].map { $0.tabs.map(backgroundLines) })
    }

    @Test func imageCheckKeepsProjectCopiesAndMovesAnEarlierProcessCopy() async throws {
        let fixture = try ProjectBackgroundFixture()
        let processes = fixture.base.appendingPathComponent("TerminalBackgrounds", isDirectory: true)
        let earlier = processes.appendingPathComponent("111", isDirectory: true)
        let current = processes.appendingPathComponent("222", isDirectory: true)
        let check = HostLayoutImageCheck(library: fixture.library, processFolder: current)

        let projectCopy = try await fixture.copy(width: 256)
        let kept = check(projectBackgroundValue(path: projectCopy))
        #expect(kept.settings == projectBackgroundValue(path: projectCopy) && kept.problem == nil)

        let picked = try await fixture.copy(in: earlier, width: 280)
        let moved = check(projectBackgroundValue(path: picked))
        let movedPath = try #require(moved.settings.imagePath)
        #expect(moved.problem == nil)
        #expect(movedPath.hasPrefix(current.path + "/"))
        #expect(TerminalBackgroundImageImporter.inspect(path: movedPath, directory: current) == .usable)
        #expect(moved.settings == projectBackgroundValue(path: movedPath))

        let notAProcess = try await fixture.copy(in: processes.appendingPathComponent("cache", isDirectory: true), width: 290)
        let refused = check(projectBackgroundValue(path: notAProcess))
        #expect(refused.settings == projectBackgroundValue(path: nil), "only a folder named for a process id is an earlier process's")
        #expect(refused.problem == .rejected)

        let gone = check(projectBackgroundValue(path: earlier.appendingPathComponent("\(String(repeating: "a", count: 64))/x.png").path))
        #expect(gone.settings == projectBackgroundValue(path: nil))
        #expect(gone.problem == .missing)
    }
}
