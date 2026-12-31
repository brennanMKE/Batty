// ProjectEditWhileWaitingTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

/// A `project edit` whose image is held keeps what changes meanwhile. The hold
/// is an event the test controls.
@MainActor
struct ProjectEditWhileWaitingTests {
    private typealias Outcome = CLIOutcome<ProjectWriteReply>

    private static let firstImage = HostedCatalogFixture.imageURL
    private static let secondImage = URL(string: "https://batty.sstools.co/backgrounds/one-02.png")!

    private func fixture() throws -> ProjectBackgroundFixture {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        f.catalogFetcher.set(.ok(try BackgroundTestImage.encoded(width: 300)), for: Self.secondImage)
        f.catalogFetcher.hold(Self.firstImage)
        f.catalogFetcher.hold(Self.secondImage)
        return f
    }

    private func succeeded(_ outcome: Outcome?) -> ProjectWriteReply? {
        if case .success(let reply)? = outcome { return reply }
        if case .failure(let message)? = outcome { Issue.record("failed: \(message)") }
        return nil
    }

    private func failure(_ outcome: Outcome?) -> String? {
        if case .failure(let message)? = outcome { return message }
        return nil
    }

    /// Starts an edit and returns once it waits for `image`.
    private func start(_ request: ProjectWriteRequest, on store: AppStateStore, _ f: ProjectBackgroundFixture, waitingFor image: URL) async -> Task<Outcome, Never> {
        let edit = Task { await store.editProjectForXPC(request) }
        var waiting = false
        while !waiting {
            let seen = f.catalogFetcher.requests.count
            if f.catalogFetcher.count(image) > 0 {
                waiting = true
            } else if await !f.catalogFetcher.waitForRequests(seen + 1) {
                Issue.record("the edit never asked for \(image.lastPathComponent)")
                break
            }
        }
        return edit
    }

    private func finish(_ edit: Task<Outcome, Never>, _ f: ProjectBackgroundFixture, _ image: URL) async -> Outcome? {
        f.catalogFetcher.release(image)
        return await awaitTaskValueBounded(edit)
    }

    private func makeStore(_ f: ProjectBackgroundFixture, _ project: Project, sessions: [SessionRuntime] = []) throws -> AppStateStore {
        let store = f.appStore(sessions: sessions)
        try store.projectStore.upsert(project)
        return store
    }

    private var imageRequest: ProjectWriteRequest {
        ProjectWriteRequest(target: "Demo", background: .hostedID(Self.firstImage.absoluteString))
    }

    @Test func anEditKeepsAChangeSavedWhileItsImageLoads() async throws {
        let f = try fixture()
        let demo = f.project(name: "Demo", background: nil)
        let store = try makeStore(f, demo)
        let edit = await start(imageRequest, on: store, f, waitingFor: Self.firstImage)

        #expect(succeeded(await store.editProjectForXPC(ProjectWriteRequest(target: "Demo", color: "red", themeDark: "Batty Dark", layout: .preset("twoByTwoGrid")))) != nil)
        #expect(succeeded(await finish(edit, f, Self.firstImage)) != nil)

        let saved = try #require(ProjectStore(fileURL: f.projectsFile).project(id: demo.id))
        #expect(saved.color == .red)
        #expect(saved.theme?.dark == "Batty Dark")
        #expect(saved.layout == .preset(.twoByTwoGrid))
        #expect(saved.background?.imagePath?.hasPrefix(f.projectFolder.path) == true)
    }

    @Test func twoEditsWithDifferentImagesAndAColorKeepAll() async throws {
        let f = try fixture()
        let demo = f.project(name: "Demo", background: nil)
        let store = try makeStore(f, demo)
        let document = ProjectLayoutDocument(preset: "horizontalSplit", panes: [
            .init(kind: "terminal", tabs: [.init(background: .init(id: Self.secondImage.absoluteString))]),
            .init(kind: "terminal"),
        ])
        let projectImage = await start(imageRequest, on: store, f, waitingFor: Self.firstImage)
        let tabImage = await start(ProjectWriteRequest(target: "Demo", layout: .document(document)), on: store, f, waitingFor: Self.secondImage)
        #expect(succeeded(await store.editProjectForXPC(ProjectWriteRequest(target: "Demo", color: "red"))) != nil)

        #expect(succeeded(await finish(tabImage, f, Self.secondImage)) != nil)
        #expect(succeeded(await finish(projectImage, f, Self.firstImage)) != nil)

        let saved = try #require(store.projectStore.project(id: demo.id))
        #expect(saved.color == .red)
        #expect(saved.background?.imagePath != nil)
        #expect(saved.layout.paneCount == 2)
        #expect(saved.layout.panes.first?.tabs.first?.background?.imagePath != nil)
    }

    @Test func anEditedFieldWinsOverTheSameFieldSavedMeanwhile() async throws {
        let f = try fixture()
        var demo = f.project(name: "Demo", background: nil)
        demo.color = .blue
        let store = try makeStore(f, demo)
        var request = imageRequest
        request.color = "blue"
        let edit = await start(request, on: store, f, waitingFor: Self.firstImage)

        #expect(succeeded(await store.editProjectForXPC(ProjectWriteRequest(target: "Demo", color: "green"))) != nil)
        #expect(succeeded(await finish(edit, f, Self.firstImage)) != nil)

        #expect(store.projectStore.project(id: demo.id)?.color == .blue)
    }

    @Test func opacityAppliesToTheImageSavedMeanwhile() async throws {
        let f = try fixture()
        let demo = f.project(name: "Demo", background: projectBackgroundValue(path: try await f.copy()))
        let store = try makeStore(f, demo)
        let document = ProjectLayoutDocument(preset: "singlePane", panes: [
            .init(kind: "terminal", tabs: [.init(background: .init(id: Self.firstImage.absoluteString))]),
        ])
        let edit = await start(ProjectWriteRequest(target: "Demo", layout: .document(document), imageOpacityPercent: 60), on: store, f, waitingFor: Self.firstImage)

        let file = f.base.appendingPathComponent("other.png")
        try BackgroundTestImage.encoded(width: 128).write(to: file)
        #expect(succeeded(await store.editProjectForXPC(ProjectWriteRequest(target: "Demo", background: .file(file.path)))) != nil)
        let other = try #require(store.projectStore.project(id: demo.id)?.background?.imagePath)
        #expect(other != demo.background?.imagePath)
        #expect(succeeded(await finish(edit, f, Self.firstImage)) != nil)

        let saved = try #require(store.projectStore.project(id: demo.id)?.background)
        #expect(saved.imagePath == other)
        #expect(saved.imageOpacity == 0.6)
    }

    @Test func aRenameWhileTheImageLoadsStillEditsThatProject() async throws {
        let f = try fixture()
        let demo = f.project(name: "Demo", background: nil)
        let store = try makeStore(f, demo)
        let edit = await start(imageRequest, on: store, f, waitingFor: Self.firstImage)

        #expect(succeeded(await store.editProjectForXPC(ProjectWriteRequest(target: "Demo", name: "Renamed"))) != nil)
        let reply = try #require(succeeded(await finish(edit, f, Self.firstImage)))

        #expect(reply.id == demo.id && reply.name == "Renamed")
        #expect(store.projectStore.projects.map(\.name) == ["Renamed"])
        #expect(store.projectStore.project(id: demo.id)?.background?.imagePath != nil)
    }

    @Test func aProjectDeletedWhileTheImageLoadsIsNotBroughtBack() async throws {
        let f = try fixture()
        let demo = f.project(name: "Demo", background: nil)
        let store = try makeStore(f, demo)
        let edit = await start(imageRequest, on: store, f, waitingFor: Self.firstImage)

        try store.projectStore.delete(id: demo.id)
        let message = failure(await finish(edit, f, Self.firstImage))

        #expect(message == "the Project was deleted while its image was loading; nothing was saved")
        #expect(store.projectStore.projects.isEmpty)
        #expect(ProjectStore(fileURL: f.projectsFile).projects.isEmpty)
    }

    @Test func anICloudChangeWhileTheImageLoadsIsKeptAndNotSentBack() async throws {
        let f = try fixture()
        var demo = f.project(name: "Demo", background: nil)
        demo.isShared = true
        let store = f.appStore()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        store.projectSyncBackendFactory = { backend }
        try store.projectStore.upsert(demo)
        let edit = await start(imageRequest, on: store, f, waitingFor: Self.firstImage)

        let stored = try #require(store.projectStore.project(id: demo.id))
        var record = stored.syncRecord(home: NSHomeDirectory())
        record.color = .red
        record.modifiedAt = stored.modifiedAt?.addingTimeInterval(1)
        backend.receive([demo.id: .record(record)])
        backend.finishChanges()
        await awaitTaskBounded(store.projectStore.syncTask)
        #expect(store.projectStore.project(id: demo.id)?.color == .red)
        #expect(succeeded(await finish(edit, f, Self.firstImage)) != nil)

        let saved = try #require(store.projectStore.project(id: demo.id))
        #expect(saved.color == .red && saved.background?.imagePath != nil)
        guard case .publish(let sent)? = backend.calls.last else {
            Issue.record("the edit was not published")
            return
        }
        #expect(sent.color == .red)
        #expect(sent.background != nil)
    }

    /// A stale "previous" would count the color as changed by this edit and
    /// put it on the Session.
    @Test func anOpenSessionKeepsItsColorWhenTheEditOnlySetTheImage() async throws {
        let f = try fixture()
        let demo = f.project(name: "Demo", background: nil)
        let store = try makeStore(f, demo)
        let session = try store.openProject(id: demo.id, mode: .openNew, contentFactory: noContent).session
        let window = try #require(store.windowOwning(sessionID: session.id))
        let edit = await start(imageRequest, on: store, f, waitingFor: Self.firstImage)

        #expect(succeeded(await store.editProjectForXPC(ProjectWriteRequest(target: "Demo", color: "green"))) != nil)
        window.setSessionColor(id: session.id, to: SessionColor.amber.rawValue)
        #expect(succeeded(await finish(edit, f, Self.firstImage)) != nil)

        #expect(session.sessionColor == .amber)
        #expect(session.backgroundOverride?.imagePath != nil)
        #expect(store.projectStore.project(id: demo.id)?.color == .green)
    }

    @Test func fromSessionCapturesTheSessionAsItIsAfterTheImageLoads() async throws {
        let f = try fixture()
        let captured = f.session(), other = f.session(2)
        let demo = f.project(name: "Demo", background: nil)
        let store = try makeStore(f, demo, sessions: [captured, other])
        _ = store.focusSessionForXPC(id: captured.id)
        #expect(store.focusedSessionIDFallback() == captured.id)
        var request = imageRequest
        request.layout = .fromSession(nil)
        let edit = await start(request, on: store, f, waitingFor: Self.firstImage)

        captured.tree.allPanes[0].tabs[0].titleOverride = "Renamed Tab"
        _ = store.focusSessionForXPC(id: other.id)
        #expect(store.focusedSessionIDFallback() == other.id)
        #expect(succeeded(await finish(edit, f, Self.firstImage)) != nil)

        let saved = try #require(store.projectStore.project(id: demo.id))
        #expect(saved.layout.paneCount == 1)
        #expect(saved.layout.panes[0].tabs[0].title == "Renamed Tab")
        #expect(captured.projectID == demo.id && other.projectID == nil)
    }

    @Test func anUnknownSessionFailsBeforeAnyDownload() async throws {
        let f = try fixture()
        let store = try makeStore(f, f.project(name: "Demo", background: nil))
        var request = imageRequest
        request.layout = .fromSession(UUID())
        #expect(failure(await store.editProjectForXPC(request)) == "unknown session id")
        #expect(f.catalogFetcher.requests.isEmpty)
    }
}
