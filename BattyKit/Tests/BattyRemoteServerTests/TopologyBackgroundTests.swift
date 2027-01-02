// TopologyBackgroundTests.swift

@testable import BattyCLITestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct TopologyBackgroundTests {
    private func apply(_ store: AppStateStore, _ level: BackgroundApplyRequest.Level, _ source: ProjectWriteRequest.BackgroundChoice?, opacity: Int? = nil, terminal: Int? = nil) async {
        _ = EditVerbsTestSupport.reply(await store.backgroundApplyForXPC(BackgroundApplyRequest(level: level, source: source, imageOpacityPercent: opacity, terminalOpacityPercent: terminal)))
    }

    private func info(_ store: AppStateStore, _ session: SessionRuntime) throws -> TopologySessionPayload {
        try #require(store.sessionInfoPayload(sessionID: session.id))
    }

    private func file(_ f: ProjectBackgroundFixture, named name: String = "harbor.png", width: Int = 128) throws -> String {
        let file = f.base.appendingPathComponent(name)
        try BackgroundTestImage.encoded(width: width).write(to: file)
        return file.path
    }

    @Test func followingLevelsOmitBackground() async throws {
        let f = try ProjectBackgroundFixture()
        let wide = try await f.copy(in: f.appWideFolder)
        SettingsPreference.writeBackground(appWideBackgroundValue(path: wide), defaults: f.testDefaults.defaults)
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let payload = try info(store, session)
        #expect(payload.background == nil)
        #expect(payload.allPanes[0].background == nil)
        #expect(payload.allTabs[0].background == nil)
    }

    @Test func sessionOwnValueIsInheritedByPanesAndTabs() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        await apply(store, .session(session.id), .file(try file(f)), opacity: 40, terminal: 70)
        let payload = try info(store, session)
        let own = try #require(payload.background?.own)
        #expect(own.opacity == 40 && own.terminalOpacity == 70)
        #expect(own.imagePath == session.backgroundOverride?.imagePath)
        #expect(payload.background?.effectiveSource == "session")
        #expect(payload.background?.effective == nil)
        let pane = try #require(payload.allPanes[0].background)
        #expect(pane.own == nil && pane.effectiveSource == "session" && pane.effective == nil)
        let tab = try #require(payload.allTabs[0].background)
        #expect(tab.own == nil && tab.effectiveSource == "session")
        #expect(tab.effective == own)
    }

    @Test func paneOwnValueWinsOverSession() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let pane = session.tree.allPanes[0]
        await apply(store, .session(session.id), .file(try file(f)), opacity: 40)
        await apply(store, .pane(pane.id), .file(try file(f, named: "pier.png", width: 200)), opacity: 60)
        let payload = try info(store, session).allPanes[0]
        let own = try #require(payload.background?.own)
        #expect(own.opacity == 60 && own.imageName == "pier")
        #expect(payload.background?.effectiveSource == "pane")
        #expect(payload.tabs[0].background?.effectiveSource == "pane")
        #expect(payload.tabs[0].background?.effective == own)
    }

    @Test func tabOwnValueWinsOverPaneAndSession() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let pane = session.tree.allPanes[0]
        await apply(store, .session(session.id), .file(try file(f)), opacity: 40)
        await apply(store, .pane(pane.id), .file(try file(f, named: "pier.png", width: 200)), opacity: 60)
        await apply(store, .tab(pane.tabs[0].id), .file(try file(f, named: "dock.png", width: 300)), opacity: 80)
        let tab = try #require(try info(store, session).allTabs[0].background)
        #expect(tab.effectiveSource == "tab")
        #expect(tab.own?.opacity == 80 && tab.own?.imageName == "dock")
        #expect(tab.effective == tab.own)
    }

    @Test func ownValueWithoutImageReportsTerminalOpacityOnly() throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        session.tree.allPanes[0].tabs[0].setBackgroundOverride(TerminalBackgroundSettings(imagePath: nil, imageOpacity: 0.4, terminalOpacity: 0.5))
        let own = try #require(try info(store, session).allTabs[0].background?.own)
        #expect(own.imagePath == nil && own.imageID == nil && own.imageName == nil && own.opacity == nil)
        #expect(own.terminalOpacity == 50)
    }

    @Test func hostedImageReportsItsURLAsImageID() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let session = f.session()
        let store = f.appStore(sessions: [session])
        await apply(store, .session(session.id), .hostedID(HostedCatalogFixture.imageURL.absoluteString))
        let own = try #require(try info(store, session).background?.own)
        #expect(own.imageID == HostedCatalogFixture.imageURL.absoluteString)
        #expect(own.opacity == 30)
    }

    @Test func myImageReportsItsDigestAsImageID() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let source = try await f.copy(in: f.appWideFolder, width: 300)
        let digest = try #require(TerminalBackgroundImageImporter.digest(ofPath: source))
        await apply(store, .pane(session.tree.allPanes[0].id), .myImage(digest: digest))
        let own = try #require(try info(store, session).allPanes[0].background?.own)
        #expect(own.imageID == digest)
    }

    @Test func pathOutsideTheLibraryHasNoImageID() throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let path = try file(f, named: "loose.png")
        session.setBackgroundOverride(TerminalBackgroundSettings(imagePath: path, imageOpacity: 0.25))
        let own = try #require(try info(store, session).background?.own)
        #expect(own.imagePath == path && own.imageID == nil && own.imageName == "loose" && own.opacity == 25)
    }

    @Test func reportedImageIDAppliesTheSameImage() async throws {
        let f = try ProjectBackgroundFixture()
        try HostedCatalogFixture.serve(f)
        let session = f.session(2)
        let store = f.appStore(sessions: [session])
        let panes = session.tree.allPanes
        await apply(store, .session(session.id), .hostedID(HostedCatalogFixture.imageURL.absoluteString))
        let hostedID = try #require(try info(store, session).background?.own?.imageID)
        await apply(store, .tab(panes[0].tabs[0].id), .hostedID(hostedID))
        #expect(panes[0].tabs[0].backgroundOverride?.imagePath == session.backgroundOverride?.imagePath)

        let source = try await f.copy(in: f.appWideFolder, width: 300)
        await apply(store, .pane(panes[1].id), .myImage(digest: try #require(TerminalBackgroundImageImporter.digest(ofPath: source))))
        let digest = try #require(try info(store, session).allPanes[1].background?.own?.imageID)
        await apply(store, .tab(panes[1].tabs[0].id), .myImage(digest: digest))
        #expect(panes[1].tabs[0].backgroundOverride?.imagePath == panes[1].backgroundOverride?.imagePath)
    }

    @Test func nonTerminalPaneHasNoBackground() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let terminal = session.tree.allPanes[0]
        let metrics = try #require(session.tree.splitPane(id: terminal.id, direction: .horizontal, kind: .systemMetrics, isSessionSelected: true))
        await apply(store, .session(session.id), .file(try file(f)))
        let panes = try info(store, session).allPanes
        #expect(panes.first { $0.id == metrics.id }?.background == nil)
        #expect(panes.first { $0.id == terminal.id }?.background?.effectiveSource == "session")
    }

    @Test func listAndSessionInfoReportTheSameBackground() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        await apply(store, .session(session.id), .file(try file(f)), opacity: 45)
        await apply(store, .tab(session.tree.allPanes[0].tabs[0].id), nil, terminal: 65)
        let listed = try #require(store.topologyPayload().windows.flatMap(\.sessions).first { $0.id == session.id })
        let single = try info(store, session)
        #expect(listed.background != nil)
        #expect(listed.background == single.background)
        #expect(listed.allTabs[0].background == single.allTabs[0].background)
    }

    @Test func buildingTheTopologyChangesNoLevel() async throws {
        let f = try ProjectBackgroundFixture()
        let session = f.session()
        let store = f.appStore(sessions: [session])
        let pane = session.tree.allPanes[0]
        await apply(store, .session(session.id), .file(try file(f)), opacity: 40)
        await apply(store, .pane(pane.id), .file(try file(f, named: "pier.png", width: 200)), opacity: 60)
        await apply(store, .tab(pane.tabs[0].id), nil, terminal: 55)
        let before = (session.backgroundOverride, pane.backgroundOverride, pane.tabs[0].backgroundOverride)
        _ = store.topologyPayload()
        _ = try info(store, session)
        #expect(session.backgroundOverride == before.0)
        #expect(pane.backgroundOverride == before.1)
        #expect(pane.tabs[0].backgroundOverride == before.2)
        #expect(before.0 != nil && before.1 != nil && before.2 != nil)
    }
}
