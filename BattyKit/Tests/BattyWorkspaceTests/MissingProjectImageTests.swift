// MissingProjectImageTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

/// An image leaves a Project only when the user takes it away, never because
/// its file isn't on this Mac (#1304).
@MainActor
struct MissingProjectImageTests {
    private typealias Layout = HostLayoutSnapshot

    /// One Mac with its own folders, `projects.json` and iCloud entries, over any number of launches.
    @MainActor
    private final class Mac {
        let f: ProjectBackgroundFixture
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let transport: FakeSharedImageTransport?
        private(set) var store: AppStateStore

        /// `sharesImages` as in Batty Beta.
        init(sharesImages: Bool = false) throws {
            f = try ProjectBackgroundFixture()
            transport = sharesImages ? FakeSharedImageTransport() : nil
            store = f.appStore()
            configure(store)
        }

        private func configure(_ store: AppStateStore) {
            let (backend, transport) = (backend, transport)
            store.projectSyncBackendFactory = { backend }
            store.sharedImageTransportFactory = { _ in transport }
            store.sharedImageNotificationCenter = f.notificationCenter
            store.projectBackgrounds = f.library
            store.downloadedImages = DownloadedImageCache(
                directory: f.downloadedFolder, fetcher: f.catalogFetcher, temporaryRoot: f.base.appendingPathComponent("downloads", isDirectory: true))
        }

        func open(_ project: Project, saving: Bool = true) throws -> SessionRuntime {
            if saving { try store.projectStore.upsert(project) }
            return try store.openProject(id: project.id, mode: .openNew, contentFactory: noContent).session
        }

        func stored(_ id: UUID) throws -> Project { try #require(store.projectStore.project(id: id)) }

        func file() throws -> Data { try Layout.capture(windows: store.windows, frame: { _ in nil }).encoded() }

        /// Quits and starts Batty with `data`, by default what it wrote.
        @discardableResult
        func relaunch(_ session: SessionRuntime, with data: Data? = nil) throws -> SessionRuntime {
            let loaded = Layout.load(try data ?? file())
            guard case .loaded(let snapshot, losses: 0) = loaded else { throw Unexpected() }
            let configure = configure
            store = AppStateStore(
                nameCache: SessionNameCache(fileURL: nil, debounce: .zero), localFolders: .unhurried(), preferences: f.testDefaults.defaults,
                projectsFileURL: f.projectsFile, backgroundGate: .acceptingEveryImage(defaults: f.testDefaults.defaults),
                layoutSnapshot: snapshot, willReadProjects: { configure($0) })
            return try #require(store.session(id: session.id))
        }

        func editor(selecting id: UUID? = nil) -> ProjectEditorViewModel {
            let model = ProjectEditorViewModel(store: store.projectStore, initialSelection: id, folders: .allPresent(), backgrounds: f.library, tabImageIdentity: store.tabImageIdentity)
            ProjectEditorWindowController.connectSaves(of: model, to: store)
            return model
        }

        /// Update Project, as the editor opens it.
        func update(_ session: SessionRuntime) throws -> ProjectEditorViewModel {
            let model = editor()
            model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .update(try #require(session.projectID)), store: store)))
            return model
        }

        @discardableResult
        func save(_ session: SessionRuntime) throws -> Project {
            let model = try update(session)
            #expect(model.save() != nil && model.pendingConflict == nil)
            return try stored(#require(session.projectID))
        }

        func remove(_ path: String) throws { try f.removeFolder(of: path) }

        /// iCloud brings what `other` has.
        func receive(from other: Mac) {
            backend.receive(other.backend.snapshot())
            store.projectStore.mergeRemote()
        }

        func published(_ id: UUID) throws -> ProjectSyncRecord {
            guard case .record(let record)? = backend.snapshot()[id] else { throw Unexpected() }
            return record
        }
    }

    private struct Unexpected: Error {}

    enum Level: CaseIterable { case project, pane, tab }

    /// A Project whose level has `value` and two Tabs, the first with its own background when `level` is `.tab`.
    private func project(_ f: ProjectBackgroundFixture, _ level: Level, _ value: TerminalBackgroundSettings, image: ProjectTabImage? = nil, shared: Bool = true) -> Project {
        var pane = ProjectPane.terminal(tabs: [ProjectTab(title: "one"), ProjectTab(title: "two")])
        if level == .tab { (pane.tabs[0].background, pane.tabs[0].image) = (value, image) }
        if level == .pane { (pane.background, pane.image) = (value, image) }
        var project = f.project(name: "Site", background: level == .project ? value : nil, layout: ProjectLayout(root: .pane(pane)))
        if level == .project, case .custom(let digest, let name)? = image { project.sharedImage = .named(digest: digest, name: name) }
        project.isShared = shared
        return project
    }

    private func digest(_ path: String) throws -> String { try #require(TerminalBackgroundImageImporter.digest(ofPath: path)) }

    private func custom(_ path: String) throws -> ProjectTabImage { .custom(digest: try digest(path), name: ((path as NSString).lastPathComponent as NSString).deletingPathExtension) }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.flatMap(\.tabs) }

    private func holder(_ session: SessionRuntime, _ level: Level) -> any BackgroundOverrideHolder {
        switch level {
        case .project: session
        case .pane: session.tree.allPanes[0]
        case .tab: tabs(session)[0]
        }
    }

    private func entry(_ project: Project, _ level: Level) -> ProjectBackgroundEntry {
        let pane = project.layout.panes[0]
        return switch level {
        case .project: ProjectBackgroundEntry(background: project.background)
        case .pane: ProjectBackgroundEntry(background: pane.background, image: pane.image)
        case .tab: ProjectBackgroundEntry(background: pane.tabs[0].background, image: pane.tabs[0].image)
        }
    }

    private func isWaiting(_ session: SessionRuntime, _ level: Level) -> Bool {
        switch level {
        case .project: session.pendingProjectImage
        case .pane: session.tree.allPanes[0].pendingImage != nil
        case .tab: tabs(session)[0].pendingTabImage != nil
        }
    }

    private func sheet(_ target: any BackgroundOverrideHolder) -> BackgroundOverrideEditor {
        BackgroundOverrideEditor(
            target: target, appWide: secondBackgroundValue(path: nil), originalOverride: target.backgroundOverride,
            replacedOverrides: target.replacedOverrides(), pending: target.pendingSnapshot(), goneAtOpen: BackgroundOverrideEditor.goneImages(of: target))
    }

    /// The Session is open with the image, and then its file goes.
    private func openThenGone(_ mac: Mac, _ level: Level) async throws -> (project: Project, session: SessionRuntime, path: String) {
        let path = try await mac.f.copy()
        let project = project(mac.f, level, projectBackgroundValue(path: path), image: try custom(path))
        let session = try mac.open(project)
        #expect(holder(session, level).backgroundOverride?.imagePath == path, "test setup")
        try mac.remove(path)
        return (project, session, path)
    }

    // MARK: - The capture

    @Test(arguments: Level.allCases)
    func anUpdateKeepsAnImageWhoseFileIsGone(_ level: Level) async throws {
        let mac = try Mac()
        let (project, session, path) = try await openThenGone(mac, level)
        let before = try mac.stored(project.id)
        let model = try mac.update(session)
        #expect(model.draft?.makeProject().isDifferent(from: before) == false && model.draft?.captureNotes.isEmpty == true)
        #expect(model.draft.map { entry($0.makeProject(), level).background } == projectBackgroundValue(path: path))
        // Something else is saved.
        tabs(session)[1].titleOverride = "renamed"
        let saved = try mac.save(session)
        #expect(saved.layout.panes[0].tabs.map(\.title) == ["one", "renamed"])
        #expect(entry(saved, level) == entry(before, level))
        #expect(try mac.save(session) == mac.stored(project.id))
        #expect(try entry(mac.stored(project.id), level) == entry(before, level))
    }

    /// With an opacity of its own, which is saved.
    @Test(arguments: Level.allCases)
    func anUpdateSavesTheOtherSettingsWithTheMissingImage(_ level: Level) async throws {
        let mac = try Mac()
        let (project, session, path) = try await openThenGone(mac, level)
        sheet(holder(session, level)).update { $0.withTerminalOpacity(0.3) }
        let saved = entry(try mac.save(session), level)
        #expect(saved.background == projectBackgroundValue(path: path).withTerminalOpacity(0.3))
        #expect(try saved.image == (level == .project ? nil : custom(path)))
        _ = project
    }

    @Test func aSharedProjectPublishesTheImageItHad() async throws {
        for level in Level.allCases {
            let mac = try Mac(sharesImages: true)
            let (project, session, path) = try await openThenGone(mac, level)
            tabs(session)[1].titleOverride = "renamed"
            _ = try mac.save(session)
            let record = try mac.published(project.id)
            #expect(record.layout.panes[0].tabs[1].title == "renamed")
            let image = try custom(path)
            switch level {
            case .project: #expect(try record.background?.image == .named(digest: digest(path), name: image.name))
            case .pane: #expect(record.layout.panes[0].image == image)
            case .tab: #expect(record.layout.panes[0].tabs[0].image == image)
            }
        }
    }

    @Test func aGoneCopyInCachesUsesTheProjectsOwn() async throws {
        let mac = try Mac()
        let path = try await mac.f.copy()
        let project = project(mac.f, .tab, projectBackgroundValue(path: path), image: try custom(path))
        let session = try mac.open(project)
        let picked = try await mac.f.copy(in: mac.f.paneFolder)
        tabs(session)[0].setBackgroundOverride(projectBackgroundValue(path: picked))
        try mac.remove(picked)
        let model = try mac.update(session)
        #expect(model.draft?.layout.panes[0].tabs[0].background?.imagePath == path)
        #expect(model.draft?.captureNotes.isEmpty == true)
        // The same after a relaunch: it is shown again.
        #expect(tabs(try mac.relaunch(session))[0].backgroundOverride == projectBackgroundValue(path: path))
    }

    @Test func aGoneBackgroundSetsImageKeepsItsURL() async throws {
        let mac = try Mac()
        let image = ProjectTabImage.hosted(url: URL(string: "https://batty.sstools.co/backgrounds/canal.png")!, name: "Canal")
        // No record on this Mac says where the file came from.
        let path = try await mac.f.copy(in: mac.f.downloadedFolder)
        let project = project(mac.f, .tab, projectBackgroundValue(path: path), image: image)
        let session = try mac.open(project)
        try mac.remove(path)
        #expect(entry(try mac.save(session), .tab).image == image)
        // The store has let go of the path, and only the place says which image it was.
        try mac.store.projectStore.clearTabImagePaths([path])
        session.setProjectBase(try mac.stored(project.id))
        tabs(session)[1].titleOverride = "renamed"
        let saved = try mac.save(session)
        #expect(saved.layout.panes[0].tabs[1].title == "renamed" && entry(saved, .tab).image == image)
        #expect(tabs(try mac.relaunch(session))[0].pendingTabImage == image)
    }

    @Test(arguments: Level.allCases)
    func aNewPictureThatVanishedKeepsTheNote(_ level: Level) async throws {
        let mac = try Mac()
        let path = try await mac.f.copy()
        let project = project(mac.f, level, projectBackgroundValue(path: path), image: try custom(path))
        let session = try mac.open(project)
        let picked = try await mac.f.copy(in: mac.f.paneFolder, width: 300)
        holder(session, level).setBackgroundOverride(secondBackgroundValue(path: picked))
        try mac.remove(picked)
        let draft = SaveSessionAsProject.draft(for: session, destination: .update(project.id), store: mac.store)
        let note = try #require(draft.captureNotes.values.first)
        #expect(draft.captureNotes.count == 1 && note.contains("Choose it again."))
        let own = entry(draft.makeProject(), level)
        if level == .project {
            #expect(own.background == secondBackgroundValue(path: path) && note.contains("keeps the image it has"))
        } else {
            // Never the older one in its place.
            #expect(own.background == secondBackgroundValue(path: nil) && own.image?.digest == TerminalBackgroundImageImporter.digest(ofPath: picked))
        }
    }

    @Test func aNewProjectStaysWithoutAnImageThatIsGone() async throws {
        let mac = try Mac()
        let (_, session, _) = try await openThenGone(mac, .tab)
        let draft = SaveSessionAsProject.draft(for: session, destination: .newProject, store: mac.store)
        #expect(draft.layout.panes[0].tabs[0].background == projectBackgroundValue(path: nil) && draft.layout.panes[0].tabs[0].image == nil)
        #expect(draft.captureNotes.count == 1)
    }

    @Test(arguments: [Level.pane, .tab])
    func fromSessionKeepsAnImageWhoseFileIsGone(_ level: Level) async throws {
        let mac = try Mac()
        let (project, session, path) = try await openThenGone(mac, level)
        tabs(session)[1].titleOverride = "renamed"
        let outcome = await mac.store.editProjectForXPC(ProjectWriteRequest(target: "Site", layout: .fromSession(session.id)))
        guard case .success = outcome else { throw Unexpected() }
        let saved = try mac.stored(project.id)
        #expect(saved.layout.panes[0].tabs[1].title == "renamed")
        #expect(try entry(saved, level) == ProjectBackgroundEntry(background: projectBackgroundValue(path: path), image: custom(path)))
    }

    // MARK: - The relaunch

    /// The image was never here.
    private func openWaiting(_ mac: Mac, _ level: Level) throws -> (project: Project, session: SessionRuntime, image: ProjectTabImage) {
        let image = ProjectTabImage.custom(digest: String(repeating: "c", count: 64), name: "Elsewhere")
        let project = project(mac.f, level, projectBackgroundValue(path: nil), image: image)
        let session = try mac.open(project)
        #expect(isWaiting(session, level), "test setup")
        return (project, session, image)
    }

    @Test(arguments: Level.allCases)
    func aRelaunchKeepsWhatIsWaitedFor(_ level: Level) throws {
        let mac = try Mac(sharesImages: true)
        var (project, session, _) = try openWaiting(mac, level)
        for name in ["first", "second"] {
            let before = try mac.stored(project.id)
            session = try mac.relaunch(session)
            #expect(isWaiting(session, level))
            #expect(try mac.update(session).draft?.makeProject().isDifferent(from: before) == false, "a relaunch is no change")
            tabs(session)[1].titleOverride = name
            let saved = try mac.save(session)
            #expect(saved.layout.panes[0].tabs[1].title == name)
            #expect(entry(saved, level) == entry(before, level) && saved.sharedImage == before.sharedImage)
        }
    }

    @Test(arguments: Level.allCases, [true, false])
    func aRelaunchWithAGoneFileKeepsTheImage(_ level: Level, hasBase: Bool) async throws {
        let mac = try Mac()
        var (project, session, _) = try await openThenGone(mac, level)
        let before = try mac.stored(project.id)
        // As a Session from Batty 1.6.6.
        if !hasBase { session.projectBase = nil }
        for name in ["first", "second"] {
            session = try mac.relaunch(session)
            #expect((session.projectBase != nil) == hasBase || name == "second")
            #expect(isWaiting(session, level) && holder(session, level).backgroundOverride == projectBackgroundValue(path: nil))
            tabs(session)[1].titleOverride = name
            let model = try mac.update(session)
            _ = model.save()
            if let conflict = model.pendingConflict { model.resolveConflict(.keepMine, for: conflict) }
            let saved = try mac.stored(project.id)
            #expect(saved.layout.panes[0].tabs[1].title == name)
            #expect(entry(saved, level).image == entry(before, level).image)
            #expect(entry(saved, level).background == entry(before, level).background)
        }
    }

    @Test func aDamagedPendingImageCostsOnlyItself() throws {
        let mac = try Mac()
        let (project, session, image) = try openWaiting(mac, .tab)
        let plain = mac.store.windows[0].addSession(title: "Plain")
        let file = try mac.file()
        let root = try #require(JSONSerialization.jsonObject(with: file) as? [String: Any])
        let entries = try #require(root["pendingImages"] as? [String: Any])
        // Only of the Project's Session, also when there is nothing to say.
        #expect(Set(entries.keys) == [session.id.uuidString])
        let tab = tabs(session)[0].id
        for damage in [7, "x", NSNull(), [:], [session.id.uuidString: 7], [session.id.uuidString: [tab.uuidString: 7]]] as [Any] {
            var changed = root
            changed["pendingImages"] = damage
            let again = try mac.relaunch(session, with: try JSONSerialization.data(withJSONObject: changed))
            #expect(again.projectID == project.id && tabs(again).map(\.titleOverride) == ["one", "two"] && mac.store.session(id: plain.id) != nil)
            // Not known isn't none: it hasn't arrived for the Project either.
            #expect(tabs(again)[0].pendingTabImage == image, "\(damage)")
        }
        // A known "none" is one.
        var none = root
        none["pendingImages"] = [session.id.uuidString: [String: Any]()]
        #expect(tabs(try mac.relaunch(session, with: try JSONSerialization.data(withJSONObject: none)))[0].pendingTabImage == nil)
    }

    /// An older Batty reads the same Sessions, and a file without a Project Session has no such key.
    @Test func theKeyIsBesideTheWindows() throws {
        let mac = try Mac()
        let (_, session, _) = try openWaiting(mac, .tab)
        var root = try #require(JSONSerialization.jsonObject(with: try mac.file()) as? [String: Any])
        #expect(root.removeValue(forKey: "pendingImages") != nil)
        for tab in tabs(session) { tab.pendingTabImage = nil }
        var none = try #require(JSONSerialization.jsonObject(with: try mac.file()) as? [String: Any])
        #expect((none.removeValue(forKey: "pendingImages") as? [String: [String: Any]])?.values.allSatisfy(\.isEmpty) == true)
        #expect((root as NSDictionary) == (none as NSDictionary) && root["schema"] as? Int == 1)
        session.unlinkProject()
        #expect(try Layout.load(mac.file()) == .loaded(#require(Layout.decode(mac.file())), losses: 0))
        #expect(try Layout.decode(mac.file())?.pendingImages == nil)
    }

    /// Batty Beta with part 2 of #1132 kept it in the run.
    @Test func theKeyOfARunningProjectIsStillRead() throws {
        let session = UUID(), project = UUID(), tab = UUID(), pane = UUID()
        let image = ProjectTabImage.custom(digest: String(repeating: "c", count: 64), name: "Elsewhere")
        var stored = Layout.Session(
            id: session, title: "Run", titleOverride: true, colorIndex: 1, colorOverride: true, notificationsMuted: false, isPaneListExpanded: false,
            layout: .pane(Layout.Pane(id: pane, isHidden: false, activeTabID: tab, tabs: [Layout.Tab(id: tab)])))
        stored.projectID = project
        var snapshot = Layout(windows: [Layout.Window(id: UUID(), sessions: [stored])])
        snapshot.projectRuns = [session.uuidString: Layout.ProjectRun(projectID: project.uuidString, pendingImages: [tab.uuidString: image])]
        #expect(snapshot.knownPendingImages == [session.uuidString: [tab.uuidString: image]])
        snapshot.pendingImages = [session.uuidString: [:]]
        #expect(snapshot.knownPendingImages == [session.uuidString: [:]], "the newer key decides")
        snapshot.pendingImages = nil
        snapshot.projectRuns?[session.uuidString]?.projectID = UUID().uuidString
        #expect(snapshot.knownPendingImages.isEmpty, "a run of another Project says nothing")
    }

    @Test func anImageThatArrivesAfterARelaunchIsShown() async throws {
        let mac = try Mac()
        for level in [Level.pane, .tab] {
            let (project, session, image) = try openWaiting(mac, level)
            let again = try mac.relaunch(session)
            sheet(holder(again, level)).update { $0.withTerminalOpacity(0.25) }
            let path = try await mac.f.copy(in: mac.f.downloadedFolder)
            mac.store.tabImageArrived(projectID: project.id, identity: image, path: path)
            #expect(holder(again, level).backgroundOverride == projectBackgroundValue(path: path).withTerminalOpacity(0.25))
            #expect(!isWaiting(again, level))
            try mac.store.projectStore.delete(id: project.id)
        }
    }

    // MARK: - Edits

    private enum Edit: CaseIterable { case sheet, verb, cancelled }

    @Test(arguments: Level.allCases)
    func anOpacityKeepsAMissingImage(_ level: Level) async throws {
        for edit in Edit.allCases {
            let mac = try Mac(sharesImages: true)
            let (project, session, _) = try openWaiting(mac, level)
            let before = try mac.stored(project.id)
            let target = holder(session, level)
            switch edit {
            case .sheet: sheet(target).update { $0.withTerminalOpacity(0.4) }
            case .cancelled:
                let sheet = sheet(target)
                sheet.update { $0.withTerminalOpacity(0.2) }
                sheet.removeImage()
                sheet.selectFollow()
                sheet.cancel()
                #expect(isWaiting(session, level) && target.backgroundOverride == projectBackgroundValue(path: nil))
                sheet.update { $0.withTerminalOpacity(0.4) }
            case .verb:
                let request: BackgroundApplyRequest.Level = switch level {
                case .project: .session(session.id)
                case .pane: .pane(session.tree.allPanes[0].id)
                case .tab: .tab(tabs(session)[0].id)
                }
                guard case .success = await mac.store.backgroundApplyForXPC(BackgroundApplyRequest(level: request, source: nil, imageOpacityPercent: nil, terminalOpacityPercent: 40)) else { throw Unexpected() }
            }
            #expect(isWaiting(session, level), "\(edit)")
            let saved = try mac.save(session)
            #expect(entry(saved, level).background == projectBackgroundValue(path: nil).withTerminalOpacity(0.4), "\(edit)")
            #expect(entry(saved, level).image == entry(before, level).image && saved.sharedImage == before.sharedImage, "\(edit)")
        }
    }

    /// Cancel in a sheet for an image whose file is gone gives it back, also when another was tried.
    @Test(arguments: Level.allCases)
    func cancelKeepsAnImageWhoseFileIsGone(_ level: Level) async throws {
        let mac = try Mac()
        let (project, session, path) = try await openThenGone(mac, level)
        let other = try await mac.f.copy(in: mac.f.paneFolder, width: 300)
        let sheet = sheet(holder(session, level))
        sheet.update { $0.pickingImage(path: other) }
        sheet.cancel()
        #expect(holder(session, level).backgroundOverride == projectBackgroundValue(path: path))
        let before = try mac.stored(project.id)
        #expect(try mac.update(session).draft?.makeProject().isDifferent(from: before) == false)
    }

    @Test func aPaneTakesOverItsActiveTabsWait() throws {
        let mac = try Mac()
        let (project, session, image) = try openWaiting(mac, .tab)
        let pane = session.tree.allPanes[0]
        #expect(pane.activeTabID == pane.tabs[0].id, "test setup")
        sheet(pane).update { $0.withTerminalOpacity(0.4) }
        #expect(pane.pendingImage == image && pane.tabs[0].backgroundOverride == nil && pane.tabs[0].pendingTabImage == nil)
        #expect(entry(try mac.save(session), .pane) == ProjectBackgroundEntry(background: projectBackgroundValue(path: nil).withTerminalOpacity(0.4), image: image))
        // The verb starts from the Pane's own value.
        let other = ProjectTabImage.custom(digest: String(repeating: "d", count: 64), name: "Other")
        pane.tabs[0].restoreBackgroundOverride(secondBackgroundValue(path: nil), pendingImage: other)
        pane.adjustBackgroundOverride(projectBackgroundValue(path: nil).withTerminalOpacity(0.7), from: pane.backgroundOverride)
        #expect(pane.pendingImage == image)
        _ = project
    }

    /// `background apply --pane` changes the Pane's own value, also when the active Tab looks the same but waits for another image.
    @Test(arguments: [true, false])
    func theVerbForAPaneTakesNothingFromItsTab(paneWaits: Bool) async throws {
        let mac = try Mac()
        let (_, session, image) = try openWaiting(mac, .pane)
        let pane = session.tree.allPanes[0]
        if !paneWaits { sheet(pane).removeImage() }
        let other = ProjectTabImage.custom(digest: String(repeating: "d", count: 64), name: "Other")
        pane.tabs[0].restoreBackgroundOverride(pane.backgroundOverride, pendingImage: other)
        #expect(pane.activeTabID == pane.tabs[0].id, "test setup")
        guard case .success = await mac.store.backgroundApplyForXPC(BackgroundApplyRequest(level: .pane(pane.id), source: nil, imageOpacityPercent: nil, terminalOpacityPercent: 40)) else { throw Unexpected() }
        #expect(pane.backgroundOverride == projectBackgroundValue(path: nil).withTerminalOpacity(0.4))
        #expect(pane.pendingImage == (paneWaits ? image : nil))
    }

    // MARK: - Only the user removes

    enum Removal: CaseIterable { case none, follow, another, verbNone }

    @Test(arguments: Removal.allCases, Level.allCases)
    func theUserRemovesAMissingImage(_ removal: Removal, _ level: Level) async throws {
        for isGone in [true, false] {
            let mac = try Mac(sharesImages: true)
            var (project, session) = if isGone {
                { ($0.project, $0.session) }(try await openThenGone(mac, level))
            } else {
                { ($0.project, $0.session) }(try openWaiting(mac, level))
            }
            // Also after a relaunch.
            session = try mac.relaunch(session)
            #expect(isWaiting(session, level), "test setup")
            let picked = try await mac.f.copy(width: 300)
            let target = holder(session, level)
            switch removal {
            case .none: sheet(target).removeImage()
            case .follow: sheet(target).selectFollow()
            case .another: sheet(target).update { $0.pickingImage(path: picked) }
            case .verbNone:
                let request: BackgroundApplyRequest.Level = switch level {
                case .project: .session(session.id)
                case .pane: .pane(session.tree.allPanes[0].id)
                case .tab: .tab(tabs(session)[0].id)
                }
                guard case .success = await mac.store.backgroundApplyForXPC(BackgroundApplyRequest(level: request, source: ProjectWriteRequest.BackgroundChoice.none, imageOpacityPercent: nil, terminalOpacityPercent: nil)) else { throw Unexpected() }
            }
            #expect(!isWaiting(session, level))
            session = try mac.relaunch(session)
            #expect(!isWaiting(session, level), "it doesn't come back")
            let saved = try mac.save(session), record = try mac.published(project.id)
            let own = entry(saved, level)
            let published = level == .project ? record.background?.image : nil
            switch removal {
            case .none:
                #expect(own.background == projectBackgroundValue(path: nil) && own.image == nil)
                if level == .project {
                    #expect(published == .removed)
                    // Also after the next Update, for a Mac that was away.
                    tabs(session)[1].titleOverride = "renamed"
                    _ = try mac.save(session)
                    #expect(try mac.published(project.id).background?.image == .removed)
                }
            case .follow, .verbNone:
                #expect(own.background == nil && own.image == nil && (level != .project || record.background == nil))
            case .another:
                #expect(own.background?.imagePath == picked)
                if level == .project { #expect(try published == .named(digest: digest(picked), name: custom(picked).name)) } else { #expect(try own.image == custom(picked)) }
            }
            #expect(record.layout.backgroundEntries.map(\.image) == saved.layout.backgroundEntries.map(\.image))
        }
    }

    /// None on a missing image leaves the value as it was. A change of the
    /// Project from another Mac must not take the level for untouched.
    @Test(arguments: [Level.pane, .tab], [true, false])
    func aRemovalThatIsNotSavedYetOutlastsAChangeOfTheProject(_ level: Level, relaunches: Bool) throws {
        let one = try Mac(), two = try Mac()
        let image = ProjectTabImage.custom(digest: String(repeating: "c", count: 64), name: "Elsewhere")
        let project = project(one.f, level, projectBackgroundValue(path: nil), image: image)
        try one.store.projectStore.upsert(project)
        two.receive(from: one)
        var session = try two.open(project, saving: false)
        sheet(holder(session, level)).removeImage()
        if relaunches { session = try two.relaunch(session) }
        for opacity in [0.35, 0.45] {
            var changed = try one.stored(project.id)
            changed.layout.root = changed.layout.root.mappingPanes { _, pane in
                var pane = pane
                pane.tabs[1].background = secondBackgroundValue(path: nil).withTerminalOpacity(opacity)
                return pane
            }
            let before = try two.stored(project.id)
            try one.store.projectStore.upsert(changed)
            two.receive(from: one)
            two.store.applyProjectSave(previous: before, saved: try two.stored(project.id))
            #expect(tabs(session)[1].backgroundOverride?.terminalOpacity == opacity, "the untouched Tab follows")
            #expect(!isWaiting(session, level) && holder(session, level).backgroundOverride == projectBackgroundValue(path: nil))
        }
        #expect(entry(try two.save(session), level) == ProjectBackgroundEntry(background: projectBackgroundValue(path: nil)))
        // Saved, the level follows the Project again.
        var again = try two.stored(project.id)
        let before = again
        again.layout = again.layout.mappingBackgroundEntries { $0.background == projectBackgroundValue(path: nil) ? ProjectBackgroundEntry(background: $0.background, image: image) : $0 }
        try two.store.projectStore.upsert(again)
        two.store.applyProjectSave(previous: before, saved: again)
        #expect(isWaiting(session, level))
    }

    /// Another image and None again in the editor: a Mac that was away still learns of the removal.
    @Test func theEditorKeepsAPublishedRemoval() async throws {
        let mac = try Mac(sharesImages: true)
        let (project, _, _) = try openWaiting(mac, .project)
        let model = mac.editor(selecting: project.id)
        sheet(model).removeImage()
        #expect(model.save() != nil)
        #expect(try mac.published(project.id).background?.image == .removed, "test setup")
        let picked = try await mac.f.copy(width: 300)
        sheet(model).update { $0.pickingImage(path: picked) }
        sheet(model).removeImage()
        model.setName("Renamed")
        #expect(model.save() != nil)
        #expect(try mac.published(project.id).background?.image == .removed)
    }

    /// In the Project Editor, and Cancel gives it back there.
    @Test(arguments: Level.allCases)
    func theEditorRemovesAMissingImage(_ level: Level) throws {
        let mac = try Mac(sharesImages: true)
        let (project, _, image) = try openWaiting(mac, level)
        let model = mac.editor(selecting: project.id)
        let target: any BackgroundOverrideHolder = switch level {
        case .project: model
        case .pane: model.projectPaneBackgroundTarget(slot: 0)
        case .tab: model.projectTabBackgroundTarget(slot: 0, tabID: model.tabIDs(slot: 0)[0])
        }
        func drafted() -> ProjectTabImage? {
            guard let draft = model.draft else { return nil }
            if level == .project { return draft.sharedImage?.digest.map { .custom(digest: $0, name: "Elsewhere") } }
            return entry(draft.makeProject(), level).image
        }
        let edits: [(BackgroundOverrideEditor) -> Void] = [{ $0.removeImage() }, { $0.selectFollow() }]
        for edit in edits {
            let sheet = sheet(target)
            sheet.update { $0.withTerminalOpacity(0.4) }
            #expect(drafted() == image, "a slider keeps it")
            edit(sheet)
            #expect(drafted() == nil || target.backgroundOverride == nil)
            sheet.cancel()
            #expect(drafted() == image && target.backgroundOverride == projectBackgroundValue(path: nil))
            #expect(!model.isDirty)
        }
        sheet(target).removeImage()
        #expect(model.isDirty && model.save() != nil)
        let record = try mac.published(project.id)
        #expect(level == .project ? record.background?.image == .removed : record.layout.backgroundEntries.allSatisfy { $0.image == nil })
        #expect(entry(try mac.stored(project.id), level) == ProjectBackgroundEntry(background: projectBackgroundValue(path: nil)))
    }

    // MARK: - What the user sees

    @Test(arguments: Level.allCases)
    func theSheetNamesAMissingImage(_ level: Level) async throws {
        let mac = try Mac(sharesImages: true)
        var (project, session, _) = try openWaiting(mac, level)
        func text(_ target: any BackgroundOverrideHolder) -> String {
            let sheet = sheet(target)
            return TerminalBackgroundControls.imageText(path: sheet.current.imagePath, missing: sheet.missingImage)
        }
        #expect(text(holder(session, level)) == "Elsewhere (not on this Mac)")
        session = try mac.relaunch(session)
        #expect(text(holder(session, level)) == "Elsewhere (not on this Mac)")
        if level == .tab { #expect(text(session.tree.allPanes[0]) == "Elsewhere (not on this Mac)", "the Pane's sheet shows the active Tab") }
        let model = mac.editor(selecting: project.id)
        let target: any BackgroundOverrideHolder = switch level {
        case .project: model
        case .pane: model.projectPaneBackgroundTarget(slot: 0)
        case .tab: model.projectTabBackgroundTarget(slot: 0, tabID: model.tabIDs(slot: 0)[0])
        }
        #expect(text(target) == "Elsewhere (not on this Mac)")
        // The value stays the same, so only the wait can tell the sheet.
        let changed = ObservedChange()
        withObservationTracking { _ = holder(session, level).missingImageName } onChange: { changed.isSeen = true }
        sheet(holder(session, level)).removeImage()
        #expect(changed.isSeen && text(holder(session, level)) == "None")
        sheet(holder(session, level)).selectFollow()
        #expect(sheet(holder(session, level)).missingImage == nil)
    }

    private nonisolated final class ObservedChange: @unchecked Sendable { var isSeen = false }

    @Test func theSheetNamesAnImageWhoseFileIsGone() async throws {
        let mac = try Mac()
        let (_, session, path) = try await openThenGone(mac, .tab)
        let name = try custom(path).name
        #expect(sheet(tabs(session)[0]).missingImage == name)
        #expect(sheet(tabs(session)[1]).missingImage == nil)
        #expect(TerminalBackgroundControls.imageText(path: path, missing: nil) == name)
        #expect(TerminalBackgroundControls.imageText(path: nil, missing: "") == "Not on this Mac")
        #expect(TerminalBackgroundControls.imageText(path: nil, missing: nil) == "None")
    }

    /// The Sidebar row's mark is as at an Open: for a file that is gone, not for an image that only hasn't arrived.
    @Test func theRowIsMarkedAfterARelaunchToo() async throws {
        for level in [Level.pane, .tab] {
            let mac = try Mac()
            var (project, session, _) = try await openThenGone(mac, level)
            for _ in 0..<2 {
                session = try mac.relaunch(session)
                #expect(session.projectBackgroundImageProblem == .missing)
            }
            sheet(holder(session, level)).removeImage()
            _ = try mac.save(session)
            #expect(session.projectBackgroundImageProblem == nil, "none is missing any more")
            #expect(try mac.relaunch(session).projectBackgroundImageProblem == nil)
            _ = project
            let other = try Mac()
            let waiting = try openWaiting(other, level).session
            #expect(try other.relaunch(waiting).projectBackgroundImageProblem == nil)
        }
    }

    // MARK: - Custom on a level that follows (#1305)

    enum Follower: CaseIterable {
        case tabOfPane, tabOfSession, paneOfSession
        var followed: Level { self == .tabOfPane ? .pane : .project }
    }

    private func holder(_ session: SessionRuntime, _ follower: Follower) -> any BackgroundOverrideHolder {
        follower == .paneOfSession ? session.tree.allPanes[0] : tabs(session)[1]
    }

    private func waited(_ session: SessionRuntime, _ follower: Follower) -> ProjectTabImage? {
        follower == .paneOfSession ? session.tree.allPanes[0].pendingImage : tabs(session)[1].pendingTabImage
    }

    private func entry(_ layout: ProjectLayout, _ follower: Follower) -> ProjectBackgroundEntry {
        let pane = layout.panes[0]
        return follower == .paneOfSession
            ? ProjectBackgroundEntry(background: pane.background, image: pane.image)
            : ProjectBackgroundEntry(background: pane.tabs[1].background, image: pane.tabs[1].image)
    }

    private func editorTarget(_ model: ProjectEditorViewModel, _ follower: Follower) -> any BackgroundOverrideHolder {
        follower == .paneOfSession ? model.projectPaneBackgroundTarget(slot: 0) : model.projectTabBackgroundTarget(slot: 0, tabID: model.tabIDs(slot: 0)[1])
    }

    private var takenOver: TerminalBackgroundSettings { projectBackgroundValue(path: nil).withTerminalOpacity(0.3) }

    @Test(arguments: Follower.allCases)
    func customTakesOverTheImageOfTheFollowedLevel(_ follower: Follower) throws {
        let mac = try Mac(sharesImages: true)
        let (project, session, image) = try openWaiting(mac, follower.followed)
        let sheet = sheet(holder(session, follower))
        #expect(sheet.isFollowing && sheet.missingImage == nil, "test setup")
        sheet.selectCustom()
        #expect(waited(session, follower) == image && isWaiting(session, follower.followed))
        #expect(holder(session, follower).backgroundOverride == projectBackgroundValue(path: nil))
        #expect(sheet.missingImage == "Elsewhere")
        sheet.update { $0.withTerminalOpacity(0.3) }
        let before = try mac.stored(project.id)
        let saved = try mac.save(session), record = try mac.published(project.id)
        #expect(entry(saved.layout, follower) == ProjectBackgroundEntry(background: takenOver, image: image))
        #expect(entry(record.layout, follower).image == image)
        #expect(entry(saved, follower.followed) == entry(before, follower.followed) && saved.sharedImage == before.sharedImage)
        if follower.followed == .project { #expect(record.background?.image == .named(digest: try #require(image.digest), name: "Elsewhere")) } else { #expect(record.layout.panes[0].image == image) }
    }

    @Test(arguments: Follower.allCases, [true, false])
    func customAfterARelaunchTakesItOverToo(_ follower: Follower, hasBase: Bool) throws {
        let mac = try Mac(sharesImages: true)
        var (project, session, image) = try openWaiting(mac, follower.followed)
        if !hasBase { session.projectBase = nil }
        session = try mac.relaunch(session)
        sheet(holder(session, follower)).selectCustom()
        #expect(waited(session, follower) == image)
        session = try mac.relaunch(session)
        #expect(waited(session, follower) == image && isWaiting(session, follower.followed))
        _ = project
    }

    /// Without iCloud only its path names the whole Project's image.
    @Test(arguments: Follower.allCases, [true, false])
    func customTakesOverAnImageWhoseFileWentBeforeARelaunch(_ follower: Follower, isHosted: Bool) async throws {
        let mac = try Mac()
        let path = try await mac.f.copy()
        var image = try custom(path)
        if isHosted {
            let url = URL(string: "https://batty.sstools.co/backgrounds/canal.png")!
            try FileManager.default.createDirectory(at: mac.f.hostedFolder, withIntermediateDirectories: true)
            try JSONEncoder().encode([HostedImageRecord(url: url, digest: try digest(path), fetchedAt: Date(timeIntervalSince1970: 0))])
                .write(to: mac.f.hostedFolder.appendingPathComponent("hosted-images.json"))
            image = .hosted(url: url, name: image.name)
        }
        var session = try mac.open(project(mac.f, follower.followed, projectBackgroundValue(path: path), image: follower.followed == .pane ? image : nil, shared: false))
        try mac.remove(path)
        session = try mac.relaunch(session)
        #expect(isWaiting(session, follower.followed), "test setup")
        sheet(holder(session, follower)).update { $0.withTerminalOpacity(0.3) }
        #expect(holder(session, follower).backgroundOverride == nil, "a slider does nothing while it follows")
        sheet(holder(session, follower)).selectCustom()
        #expect(waited(session, follower) == image)
        #expect(entry(try mac.save(session).layout, follower).image == image)
    }

    @Test func aTabAddedLaterTakesItOverToo() throws {
        for level in [Level.pane, .project] {
            let mac = try Mac()
            let (_, session, image) = try openWaiting(mac, level)
            let added = session.tree.allPanes[0].addTab()
            sheet(added).selectCustom()
            #expect(added.pendingTabImage == image)
            guard level == .project else { continue }
            let split = session.tree.splitFocusedPane(direction: .horizontal)
            sheet(split.tabs[0]).selectCustom()
            #expect(split.tabs[0].pendingTabImage == image)
            sheet(split.addTab()).selectCustom()
            #expect(split.tabs[1].pendingTabImage == image)
        }
    }

    /// Another Mac changed only the image. The relaunched Session is still compared with the older Project.
    @Test(arguments: [Follower.tabOfSession, .paneOfSession], [true, false])
    func customTakesTheImageThatTheProjectHasNow(_ follower: Follower, relaunches: Bool) throws {
        let mac = try Mac()
        var (project, session, image) = try openWaiting(mac, .project)
        let before = try mac.stored(project.id)
        var changed = before
        let digest = String(repeating: "d", count: 64)
        changed.sharedImage = .named(digest: digest, name: "Newer")
        #expect(changed.background == before.background && image.digest != digest, "test setup")
        try mac.store.projectStore.upsert(changed)
        mac.store.applyProjectSave(previous: before, saved: try mac.stored(project.id))
        if relaunches {
            session = try mac.relaunch(session)
            #expect(session.projectBase?.project.sharedImage == before.sharedImage, "test setup")
        }
        sheet(holder(session, follower)).selectCustom()
        #expect(waited(session, follower) == .custom(digest: digest, name: "Newer"))
    }

    /// As when Save as Project links a Session.
    @Test func customTakesOverTheImageOfABackgroundGivenLater() throws {
        let mac = try Mac()
        let image = ProjectTabImage.custom(digest: String(repeating: "c", count: 64), name: "Elsewhere")
        let session = mac.store.windows[0].addSession(title: "Plain")
        mac.store.seedProjectBackground(project(mac.f, .project, projectBackgroundValue(path: nil), image: image), on: session)
        sheet(tabs(session)[0]).selectCustom()
        #expect(tabs(session)[0].pendingTabImage == image)
    }

    @Test(arguments: Follower.allCases, [true, false])
    func aTakenOverImageThatArrivesKeepsTheNewOpacity(_ follower: Follower, asSharedImage: Bool) async throws {
        guard follower.followed == .project || !asSharedImage else { return }
        let mac = try Mac()
        let (project, session, image) = try openWaiting(mac, follower.followed)
        let target = holder(session, follower)
        sheet(target).selectCustom()
        sheet(target).update { $0.withTerminalOpacity(0.3) }
        let open = sheet(target)
        open.update { $0.withTerminalOpacity(0.7) }
        if follower != .paneOfSession {
            // A sheet where None was chosen when it arrives.
            tabs(session)[0].restoreBackgroundOverride(takenOver, pendingImage: image)
        }
        let removed = sheet(tabs(session)[0])
        if follower != .paneOfSession { removed.removeImage() }
        let path = try await mac.f.copy(in: mac.f.downloadedFolder)
        if asSharedImage {
            mac.store.sharedImageArrived(project: try mac.stored(project.id), path: path)
        } else {
            mac.store.tabImageArrived(projectID: project.id, identity: image, path: path)
        }
        #expect(target.backgroundOverride == projectBackgroundValue(path: path).withTerminalOpacity(0.7))
        #expect(waited(session, follower) == nil)
        open.cancel()
        #expect(target.backgroundOverride == projectBackgroundValue(path: path).withTerminalOpacity(0.3) && waited(session, follower) == nil)
        if follower != .paneOfSession {
            #expect(tabs(session)[0].backgroundOverride == takenOver, "None keeps it away")
            removed.cancel()
            #expect(tabs(session)[0].backgroundOverride == takenOver.withImagePath(path) && tabs(session)[0].pendingTabImage == nil)
        }
    }

    /// One image can have another name on another Mac.
    @Test func aSharedImageArrivesUnderAnotherNameToo() async throws {
        let mac = try Mac()
        let (project, session, image) = try openWaiting(mac, .project)
        let tab = tabs(session)[1], pane = session.tree.allPanes[0]
        let renamed = ProjectTabImage.custom(digest: try #require(image.digest), name: "Renamed")
        let other = ProjectTabImage.hosted(url: URL(string: "https://batty.sstools.co/backgrounds/canal.png")!, name: "Elsewhere")
        tab.restoreBackgroundOverride(takenOver, pendingImage: renamed)
        pane.restoreBackgroundOverride(takenOver)
        pane.pendingImage = other
        let open = sheet(tab)
        let path = try await mac.f.copy(in: mac.f.downloadedFolder)
        mac.store.sharedImageArrived(project: try mac.stored(project.id), path: path)
        #expect(tab.backgroundOverride == takenOver.withImagePath(path))
        open.cancel()
        #expect(tab.backgroundOverride == takenOver.withImagePath(path) && tab.pendingTabImage == nil)
        #expect(pane.backgroundOverride == takenOver && pane.pendingImage == other, "not the image it waits for")
    }

    @Test(arguments: Follower.allCases)
    func noneAfterCustomRemovesItForThatLevelOnly(_ follower: Follower) throws {
        let mac = try Mac(sharesImages: true)
        var (project, session, image) = try openWaiting(mac, follower.followed)
        let before = try mac.stored(project.id)
        sheet(holder(session, follower)).selectCustom()
        #expect(waited(session, follower) == image, "test setup")
        sheet(holder(session, follower)).removeImage()
        #expect(waited(session, follower) == nil && isWaiting(session, follower.followed))
        let saved = try mac.save(session)
        #expect(entry(saved.layout, follower) == ProjectBackgroundEntry(background: projectBackgroundValue(path: nil)))
        #expect(entry(saved, follower.followed) == entry(before, follower.followed) && saved.sharedImage == before.sharedImage)
        session = try mac.relaunch(session)
        #expect(waited(session, follower) == nil && isWaiting(session, follower.followed))
        // Following again and then Custom takes over what the followed level has.
        sheet(holder(session, follower)).selectFollow()
        sheet(holder(session, follower)).selectCustom()
        #expect(waited(session, follower) == image)
    }

    @Test(arguments: Follower.allCases)
    func cancelAfterCustomFollowsAgain(_ follower: Follower) throws {
        let mac = try Mac()
        let (project, session, image) = try openWaiting(mac, follower.followed)
        let before = try mac.stored(project.id)
        for leave in [{ $0.cancel() }, { $0.selectFollow() }] as [(BackgroundOverrideEditor) -> Void] {
            let sheet = sheet(holder(session, follower))
            sheet.selectCustom()
            #expect(waited(session, follower) == image, "test setup")
            leave(sheet)
            #expect(sheet.isFollowing && waited(session, follower) == nil)
            #expect(try mac.update(session).draft?.makeProject().isDifferent(from: before) == false)
        }
    }

    @Test(arguments: Follower.allCases)
    func customTakesNoImageThatNobodyWaitsFor(_ follower: Follower) async throws {
        let none = try Mac()
        let without = try none.open(project(none.f, follower.followed, projectBackgroundValue(path: nil)))
        sheet(holder(without, follower)).selectCustom()
        #expect(holder(without, follower).backgroundOverride == projectBackgroundValue(path: nil) && waited(without, follower) == nil)

        let mac = try Mac()
        let (_, session, _) = try openWaiting(mac, follower.followed)
        sheet(holder(session, follower.followed)).removeImage()
        sheet(holder(session, follower)).selectCustom()
        #expect(waited(session, follower) == nil, "None was chosen there")

        let here = try Mac()
        let path = try await here.f.copy()
        let shown = try here.open(project(here.f, follower.followed, projectBackgroundValue(path: path), image: try custom(path)))
        sheet(holder(shown, follower)).selectCustom()
        #expect(holder(shown, follower).backgroundOverride == projectBackgroundValue(path: path) && waited(shown, follower) == nil)
    }

    /// Only the level that the shown value comes from is asked.
    @Test func customAsksOnlyTheLevelItFollows() throws {
        let mac = try Mac()
        let (_, session, _) = try openWaiting(mac, .project)
        let pane = session.tree.allPanes[0], tab = tabs(session)[1]
        // The Pane has its own background without an image.
        pane.setBackgroundOverride(takenOver)
        sheet(tab).selectCustom()
        #expect(tab.backgroundOverride == takenOver && tab.pendingTabImage == nil)
        sheet(tab).selectFollow()
        pane.setBackgroundOverride(nil)
        // The Session's value is gone, so Settings is shown.
        session.restoreBackgroundOverride(nil, pending: true, problem: nil)
        for target in [tab, pane] as [any BackgroundOverrideHolder] {
            #expect(sheet(target).effective.source == .settings, "test setup")
            sheet(target).selectCustom()
            #expect(tab.pendingTabImage == nil && pane.pendingImage == nil)
            sheet(target).selectFollow()
        }
        // A value with a path brings its image itself.
        session.restoreBackgroundOverride(projectBackgroundValue(path: "/gone/photo.png"), pending: true, problem: nil)
        for target in [tab, pane] as [any BackgroundOverrideHolder] {
            sheet(target).selectCustom()
            #expect(target.backgroundOverride?.imagePath == "/gone/photo.png" && tab.pendingTabImage == nil && pane.pendingImage == nil)
            sheet(target).selectFollow()
        }
    }

    @Test(arguments: Follower.allCases)
    func customInTheEditorTakesOverTheDraftsImage(_ follower: Follower) throws {
        let mac = try Mac(sharesImages: true)
        let (project, _, image) = try openWaiting(mac, follower.followed)
        let model = mac.editor(selecting: project.id)
        let target = editorTarget(model, follower)
        let cancelled = sheet(target)
        cancelled.selectCustom()
        #expect(cancelled.missingImage == "Elsewhere")
        cancelled.cancel()
        #expect(!model.isDirty)
        sheet(target).selectCustom()
        sheet(target).update { $0.withTerminalOpacity(0.3) }
        #expect(model.save() != nil)
        #expect(entry(try mac.stored(project.id).layout, follower) == ProjectBackgroundEntry(background: takenOver, image: image))
        #expect(entry(try mac.published(project.id).layout, follower).image == image)
        // None there, and the level takes nothing over.
        sheet(target).selectFollow()
        let followed: any BackgroundOverrideHolder = follower.followed == .project ? model : model.projectPaneBackgroundTarget(slot: 0)
        sheet(followed).removeImage()
        sheet(target).selectCustom()
        #expect(sheet(target).missingImage == nil && model.draft.map { entry($0.makeProject().layout, follower).image } == .some(nil))
    }

    @Test(arguments: [Follower.tabOfSession, .paneOfSession], [true, false])
    func anArrivedImageReachesACustomTabInTheEditor(_ follower: Follower, isRemovedInTheDraft: Bool) async throws {
        let mac = try Mac()
        let (project, _, _) = try openWaiting(mac, .project)
        let model = mac.editor(selecting: project.id)
        sheet(editorTarget(model, follower)).selectCustom()
        sheet(editorTarget(model, follower)).update { $0.withTerminalOpacity(0.3) }
        if isRemovedInTheDraft { sheet(model).removeImage() }
        let path = try await mac.f.copy()
        model.sharedImageArrived(projectID: project.id, path: path)
        #expect(editorTarget(model, follower).backgroundOverride == takenOver.withImagePath(path))
        #expect(model.draft?.background?.imagePath == (isRemovedInTheDraft ? nil : path))
    }

    /// The Update draft has its own background, and another Mac chose another image meanwhile.
    @Test(arguments: [Follower.tabOfSession, .paneOfSession])
    func anotherImageThatArrivesLeavesAnUpdateDraftWaiting(_ follower: Follower) async throws {
        let mac = try Mac()
        let (project, session, image) = try openWaiting(mac, .project)
        sheet(session).update { $0.withTerminalOpacity(0.3) }
        let model = try mac.update(session)
        sheet(editorTarget(model, follower)).selectCustom()
        let path = try await mac.f.copy()
        var changed = try mac.stored(project.id)
        changed.background = projectBackgroundValue(path: nil).withTerminalOpacity(0.7)
        changed.sharedImage = .named(digest: try digest(path), name: "Newer")
        try mac.store.projectStore.upsert(changed)
        #expect(model.draft?.sharedImage?.digest == image.digest && image.digest != changed.sharedImage?.digest, "test setup")
        model.sharedImageArrived(projectID: project.id, path: path)
        #expect(editorTarget(model, follower).backgroundOverride == takenOver)
        #expect(sheet(editorTarget(model, follower)).missingImage == "Elsewhere")
        #expect(model.draft?.background == takenOver)
    }

    /// The Project is saved while the Session's sheet shows None, and then Cancel.
    @Test(arguments: [Follower.tabOfSession, .paneOfSession])
    func customTakesItOverAfterACancelledNoneOnTheSession(_ follower: Follower) throws {
        let mac = try Mac()
        let (project, session, image) = try openWaiting(mac, .project)
        let open = sheet(session)
        open.removeImage()
        #expect(!session.pendingProjectImage, "test setup")
        let before = try mac.stored(project.id)
        var changed = before
        changed.name = "Renamed"
        try mac.store.projectStore.upsert(changed)
        mac.store.applyProjectSave(previous: before, saved: try mac.stored(project.id))
        open.cancel()
        sheet(holder(session, follower)).selectCustom()
        #expect(waited(session, follower) == image)
    }

    // MARK: - Two Macs

    @Test func anUpdateOnAMacWithoutTheImageLeavesItOnTheOther() async throws {
        let one = try Mac(), two = try Mac()
        let path = try await one.f.copy()
        let project = project(one.f, .tab, projectBackgroundValue(path: path), image: try custom(path))
        try one.store.projectStore.upsert(project)
        two.receive(from: one)
        var session = try two.open(project, saving: false)
        session = try two.relaunch(session)
        tabs(session)[1].titleOverride = "renamed"
        _ = try two.save(session)
        one.receive(from: two)
        #expect(try one.stored(project.id).layout.panes[0].tabs[1].title == "renamed")
        #expect(try entry(one.stored(project.id), .tab) == ProjectBackgroundEntry(background: projectBackgroundValue(path: path), image: custom(path)))
        // None there takes it from both.
        sheet(tabs(session)[0]).removeImage()
        _ = try two.save(session)
        one.receive(from: two)
        #expect(try entry(one.stored(project.id), .tab) == ProjectBackgroundEntry(background: projectBackgroundValue(path: nil)))
    }

    @Test(arguments: Follower.allCases)
    func customOnTheOtherMacLeavesThePictureHere(_ follower: Follower) async throws {
        let one = try Mac(sharesImages: true), two = try Mac(sharesImages: true)
        let path = try await one.f.copy()
        let project = project(one.f, follower.followed, projectBackgroundValue(path: path), image: try custom(path))
        try one.store.projectStore.upsert(project)
        two.receive(from: one)
        let away = try two.open(project, saving: false)
        #expect(isWaiting(away, follower.followed), "test setup")
        sheet(holder(away, follower)).selectCustom()
        sheet(holder(away, follower)).update { $0.withTerminalOpacity(0.3) }
        _ = try two.save(away)
        one.receive(from: two)
        let session = try one.open(project, saving: false)
        #expect(holder(session, follower).backgroundOverride == takenOver.withImagePath(path))
        #expect(holder(session, follower.followed).backgroundOverride == projectBackgroundValue(path: path))
    }

    /// Remove in Background Images is for this Mac.
    @Test(arguments: [Level.pane, .tab])
    func anUpdateAfterRemoveLeavesTheOtherMacs(_ level: Level) async throws {
        let mac = try Mac()
        let path = try await mac.f.copy()
        let project = project(mac.f, level, projectBackgroundValue(path: path), image: try custom(path))
        var session = try mac.open(project)
        try mac.store.clearBackgroundImageUses(digest: try digest(path))
        #expect(holder(session, level).backgroundOverride == projectBackgroundValue(path: nil) && isWaiting(session, level))
        session = try mac.relaunch(session)
        tabs(session)[1].titleOverride = "renamed"
        _ = try mac.save(session)
        #expect(try mac.published(project.id).layout.backgroundEntries.compactMap(\.image) == [custom(path)])
    }

    /// Two Macs with one Shared Project: edits, relaunches, files that go and
    /// Updates in any order. A Tab's image changes only where the user changed it.
    @Test(arguments: [false, true])
    func onlyTheUserTakesAnImageFromAProject(sharesImages: Bool) async throws {
        var random = RunningProjectRandom(state: sharesImages ? 1304 : 41304)
        var updates = 0, relaunches = 0, gone = 0, removals = 0, kept = 0, taken = 0
        for round in 0..<40 {
            let macs = [try Mac(sharesImages: sharesImages), try Mac(sharesImages: sharesImages)]
            // Pictures of each Mac's own: the first has those of the Project.
            var pictures: [String] = []
            for width in [64, 72, 80, 88, 96] { pictures.append(try await macs[0].f.copy(width: width)) }
            let others = [try await macs[0].f.copy(in: macs[0].f.paneFolder, width: 104), try await macs[1].f.copy(in: macs[1].f.paneFolder, width: 112)]
            let count = 3
            var pane = ProjectPane.terminal(tabs: try (0..<count).map { index in
                ProjectTab(title: "tab \(index)", background: projectBackgroundValue(path: pictures[index]).withImageOpacity(Double(index + 1) / 10), image: try custom(pictures[index]))
            })
            (pane.background, pane.image) = (secondBackgroundValue(path: pictures[3]), try custom(pictures[3]))
            var project = macs[0].f.project(name: "Site", background: appWideBackgroundValue(path: pictures[4]), layout: ProjectLayout(root: .pane(pane)))
            project.isShared = true
            try macs[0].store.projectStore.upsert(project)
            macs[1].receive(from: macs[0])
            let id = project.id
            // Places by index: the Tabs, then the Pane, then the whole Project.
            let places = count + 2
            func images(_ project: Project) -> [String?] {
                let pane = project.layout.panes[0]
                return (0..<count).map { index in pane.tabs.first { ($0.title ?? "").hasSuffix("\(index)") }?.image?.digest } + [pane.image?.digest, sharesImages ? project.sharedImage?.digest : nil]
            }
            let original = images(try macs[0].stored(id))
            #expect(original.compactMap { $0 }.count == (sharesImages ? 5 : 4), "test setup")
            var allowed = original.map { Set([$0]) }
            var sessions = [try macs[0].open(project, saving: false), try macs[1].open(project, saving: false)]
            func check(_ why: String) throws {
                for mac in macs {
                    let now = images(try mac.stored(id))
                    for place in 0..<places { #expect(allowed[place].contains(now[place]), "round \(round), \(why), place \(place)") }
                }
            }
            func target(_ side: Int, _ place: Int) -> any BackgroundOverrideHolder {
                let session = sessions[side]
                if place == count + 1 { return session }
                if place == count { return session.tree.allPanes[0] }
                return tabs(session).first { ($0.titleOverride ?? "").hasSuffix("\(place)") } ?? session
            }
            for step in 0..<14 {
                let side = Int.random(in: 0...1, using: &random)
                let place = random.chance(25) ? count + 1 : Int.random(in: 0..<count, using: &random)
                switch Int.random(in: 0..<10, using: &random) {
                case 0, 1: tabs(sessions[side]).randomElement(using: &random).map { $0.titleOverride = "\(random.next() % 1000) " + String($0.titleOverride?.last ?? "0") }
                case 2, 3: sheet(target(side, place)).update { $0.withTerminalOpacity(Double(step + 1) / 20) }
                case 4:
                    let folder = macs[side].f.projectFolder
                    if let name = try? FileManager.default.contentsOfDirectory(atPath: folder.path).sorted().randomElement(using: &random) {
                        try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
                        gone += 1
                    }
                case 5:
                    sessions[side] = try macs[side].relaunch(sessions[side])
                    relaunches += 1
                case 6 where random.chance(40):
                    removals += 1
                    allowed[place].insert(nil)
                    sheet(target(side, place)).removeImage()
                case 7 where random.chance(40):
                    removals += 1
                    try allowed[place].insert(digest(others[side]))
                    target(side, place).setBackgroundOverride(projectBackgroundValue(path: others[side]))
                default:
                    let model = try macs[side].update(sessions[side])
                    _ = model.save()
                    if let conflict = model.pendingConflict { model.resolveConflict(random.chance(50) ? .keepMine : .useSaved, for: conflict) }
                    updates += 1
                    try check("update")
                    if random.chance(70) {
                        macs[1 - side].receive(from: macs[side])
                        try check("sync")
                    }
                }
            }
            for side in 0...1 {
                let model = try macs[side].update(sessions[side])
                _ = model.save()
                if let conflict = model.pendingConflict { model.resolveConflict(.keepMine, for: conflict) }
                macs[1 - side].receive(from: macs[side])
                try check("the end")
            }
            let end = images(try macs[0].stored(id))
            kept += zip(allowed, end).filter { $0.count == 1 && $1 != nil }.count
            taken += zip(original, end).filter { $0 != $1 }.count
        }
        #expect(updates > 60 && relaunches > 30 && gone > 15 && removals > 20 && kept > 80 && taken > 15, "\(updates) \(relaunches) \(gone) \(removals) \(kept) \(taken)")
    }
}
