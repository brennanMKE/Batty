// SessionPictureTests.swift

import Foundation
import GhosttyTerminal
import Synchronization
import Testing
@testable import BattyKit

private nonisolated final class PictureDecodes: Sendable {
    private let paths = Mutex<[String]>([])
    var decoded: [String] { paths.withLock { $0 } }

    func decode(_ path: String) -> SpanningPicture? {
        paths.withLock { $0.append(path) }
        return SpanningPicture.decode(path: path)
    }
}

/// A Session's image, from its override to its terminals' configurations.
@MainActor
final class SessionPictureTests {
    private let fixture: ProjectBackgroundFixture
    private let counter = PictureDecodes()
    private let pictures: SpanningPictureStore

    init() throws {
        fixture = try ProjectBackgroundFixture()
        pictures = SpanningPictureStore { [counter] in counter.decode($0) }
    }

    private func session(panes: Int = 1) -> SessionRuntime {
        let session = fixture.session(panes)
        session.spanningPictures = pictures
        return session
    }

    private func value(_ path: String?, imageOpacity: Double = 0.15, terminalOpacity: Double = 1, cells: Bool = false) -> TerminalBackgroundSettings {
        TerminalBackgroundSettings(imagePath: path, imageOpacity: imageOpacity, terminalOpacity: terminalOpacity, opacityAffectsCells: cells)
    }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] {
        session.tree.allPanes.flatMap(\.tabs)
    }

    @Test func aSessionsImageIsDrawnOnceAndItsTerminalsAreClear() async throws {
        let session = session(panes: 2)
        session.setBackgroundOverride(value(try await fixture.copy()))
        for tab in tabs(session) { #expect(backgroundLines(tab) == []) }
        #expect(session.spanningBackground == nil)

        await session.pictureLoad?.value
        #expect(session.spanningBackground != nil)
        for tab in tabs(session) { #expect(backgroundLines(tab) == ["background-opacity = 0"]) }
        #expect(counter.decoded.count == 1)
    }

    @Test func laterTabsAndSplitsFollowThePicture() async throws {
        let session = session()
        session.setBackgroundOverride(value(try await fixture.copy()))
        await session.pictureLoad?.value
        let added = try #require(session.tree.allPanes.first).addTab()
        #expect(backgroundLines(added) == ["background-opacity = 0"])
        session.tree.splitFocusedPane(direction: .horizontal)
        #expect(tabs(session).count == 3)
        for tab in tabs(session) { #expect(backgroundLines(tab) == ["background-opacity = 0"]) }
    }

    @Test func aPaneOrTabWithItsOwnImageStillDrawsIt() async throws {
        let session = session(panes: 2)
        session.setBackgroundOverride(value(try await fixture.copy()))
        await session.pictureLoad?.value
        let own = try await fixture.copy(width: 128)
        let panes = session.tree.allPanes
        panes[0].setBackgroundOverride(projectBackgroundValue(path: own))
        #expect(backgroundLines(panes[0].tabs[0]) == projectBackgroundLines(path: own))
        panes[1].tabs[0].setBackgroundOverride(projectBackgroundValue(path: own))
        #expect(backgroundLines(panes[1].tabs[0]) == projectBackgroundLines(path: own))
        panes[0].setBackgroundOverride(nil)
        #expect(backgroundLines(panes[0].tabs[0]) == ["background-opacity = 0"])
        #expect(session.spanningBackground != nil)
    }

    @Test func removingTheImageMakesTheTerminalsSolidAndFreesIt() async throws {
        let session = session()
        session.setBackgroundOverride(value(try await fixture.copy()))
        await session.pictureLoad?.value
        weak let picture = session.spanningPicture
        #expect(picture != nil)
        session.setBackgroundOverride(value(nil, terminalOpacity: 0.7))
        #expect(session.spanningPicture == nil)
        #expect(picture == nil)
        #expect(backgroundLines(tabs(session)[0]) == ["background-opacity = 0.7"])
        session.setBackgroundOverride(nil)
        #expect(backgroundLines(tabs(session)[0]) == [])
    }

    @Test func aMissingImageLeavesTheTerminalsSolid() async throws {
        let session = session()
        session.setBackgroundOverride(value("/tmp/batty-no-such-folder/photo.png", imageOpacity: 0.5))
        await session.pictureLoad?.value
        #expect(session.spanningBackground == nil)
        #expect(backgroundLines(tabs(session)[0]) == [])
    }

    @Test func aBrokenImageLeavesTheTerminalsSolidAndNeverReachesLibghostty() async throws {
        let path = try await fixture.copy()
        var bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        bytes[bytes.count / 2] ^= 0xFF
        try bytes.write(to: URL(fileURLWithPath: path))
        let session = session()
        session.setBackgroundOverride(value(path, terminalOpacity: 0.8))
        await session.pictureLoad?.value
        #expect(session.spanningBackground == nil)
        #expect(backgroundLines(tabs(session)[0]) == ["background-opacity = 0.8"])
        #expect(!tabs(session)[0].terminal.renderedConfig.contains("photo.png"))
    }

    @Test func aFileThatIsNotAnImageLeavesTheTerminalsSolid() async throws {
        let file = fixture.base.appendingPathComponent("text.png")
        try Data("not a picture".utf8).write(to: file)
        let session = session()
        session.setBackgroundOverride(value(file.path))
        await session.pictureLoad?.value
        #expect(session.spanningBackground == nil)
        #expect(backgroundLines(tabs(session)[0]) == [])
    }

    @Test func aBrokenNewImageTakesTheOldPictureAway() async throws {
        let session = session()
        session.setBackgroundOverride(value(try await fixture.copy()))
        await session.pictureLoad?.value
        session.setBackgroundOverride(value("/tmp/batty-no-such-folder/photo.png"))
        #expect(session.spanningBackground != nil, "the old picture stays while the new one is read")
        await session.pictureLoad?.value
        #expect(session.spanningBackground == nil)
        #expect(backgroundLines(tabs(session)[0]) == [])
    }

    @Test func changingTheOpacityOfAPictureDecodesNothingAndLeavesTheTerminalsAlone() async throws {
        let path = try await fixture.copy()
        let session = session()
        session.setBackgroundOverride(value(path))
        await session.pictureLoad?.value
        session.setBackgroundOverride(value(path, imageOpacity: 0.6, terminalOpacity: 0.5))
        #expect(session.pictureLoad == nil)
        #expect(counter.decoded.count == 1)
        #expect(session.spanningBackground?.layerOpacity == 0.5)
        #expect(session.spanningBackground?.pictureOpacity == 0.6)
        #expect(backgroundLines(tabs(session)[0]) == ["background-opacity = 0"])
        session.setBackgroundOverride(value(path, imageOpacity: 0))
        #expect(session.spanningBackground == nil)
        #expect(backgroundLines(tabs(session)[0]) == [])
    }

    @Test func aSecondSessionSharesTheDecodedPicture() async throws {
        let path = try await fixture.copy()
        let first = session()
        let second = session()
        first.setBackgroundOverride(value(path))
        second.setBackgroundOverride(value(path))
        await first.pictureLoad?.value
        await second.pictureLoad?.value
        #expect(counter.decoded.count == 1)
        #expect(first.spanningPicture === second.spanningPicture)
        let third = session()
        third.setBackgroundOverride(value(path))
        #expect(third.spanningBackground != nil, "a picture that is already decoded shows at once")
        #expect(backgroundLines(tabs(third)[0]) == ["background-opacity = 0"])
    }

    @Test func fadedCellsKeepTheTerminalsShareOfTheColor() async throws {
        let session = session()
        session.setBackgroundOverride(value(try await fixture.copy(), imageOpacity: 0.5, terminalOpacity: 0.5, cells: true))
        await session.pictureLoad?.value
        #expect(backgroundLines(tabs(session)[0]) == ["background-opacity = 0.25", "background-opacity-cells = true"])
    }

    /// OSC 11 and its reset, as libghostty reports them.
    @Test func aProgramsOwnBackgroundColorShowsOverThePicture() async throws {
        let session = session()
        let tab = tabs(session)[0]
        session.setBackgroundOverride(value(try await fixture.copy(), imageOpacity: 0.25))
        await session.pictureLoad?.value
        let ownColor = tab.terminal.controller.backgroundColor

        tab.terminalDelegate.terminalDidChangeColor(TerminalColorChange(kind: .background, color: TerminalColor(red: 120, green: 1, blue: 2)))
        await awaitTerminalStatePublish { backgroundLines(tab) == ["background-opacity = 0.75"] }
        #expect(backgroundLines(tab) == ["background-opacity = 0.75"])

        tab.terminalDelegate.terminalDidChangeColor(TerminalColorChange(kind: .background, color: ownColor))
        await awaitTerminalStatePublish { backgroundLines(tab) == ["background-opacity = 0"] }
        #expect(backgroundLines(tab) == ["background-opacity = 0"])
    }

    @Test func aProgramsOwnBackgroundColorChangesNothingWithoutAPicture() async {
        let session = session()
        let tab = tabs(session)[0]
        let before = tab.terminal.renderedConfig
        let color = TerminalColor(red: 120, green: 1, blue: 2)
        tab.terminalDelegate.terminalDidChangeColor(TerminalColorChange(kind: .background, color: color))
        await awaitTerminalStatePublish { tab.terminal.backgroundColor == color }
        #expect(tab.terminal.renderedConfig == before)
    }

    @Test func seeThroughFollowsTheSettingAndNotTheClearTerminals() async throws {
        let path = try await fixture.copy()
        let session = session()
        let store = fixture.appStore(sessions: [session])
        let window = try #require(store.windows.first)
        session.setBackgroundOverride(value(path))
        #expect(!store.isWindowSeeThrough(window))
        await session.pictureLoad?.value
        #expect(backgroundLines(tabs(session)[0]) == ["background-opacity = 0"])
        #expect(!store.isWindowSeeThrough(window))
        session.setBackgroundOverride(value(path, terminalOpacity: 0.9))
        #expect(store.isWindowSeeThrough(window))
    }

    @Test func aPictureKeepsTheImportersPixelSize() async throws {
        let path = try await fixture.copy(width: 300)
        let picture = try #require(SpanningPicture.decode(path: path))
        #expect(picture.pixelSize == CGSize(width: 300, height: 256))
        #expect(picture.surface.width == 300 && picture.surface.height == 256)
    }
}
