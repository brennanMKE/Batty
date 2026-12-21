// ReplayAlertGhosttyTests.swift

import AppKit
@testable import BattyKit
import Foundation
import GhosttyTerminal
import Testing

/// Bells and desktop notifications in replayed output rang when the output
/// was live; through the real libghostty they never reach the view state,
/// while live ones queued right behind the replay still do. Ghostty itself
/// swallows a bell or notification that follows another of its kind within
/// a short window, so each test raises at most one of each live.
@MainActor
@Suite(.serialized)
struct ReplayAlertGhosttyTests {
    private final class Hosted {
        let window: NSWindow
        let view: AppTerminalView
        let state: TerminalViewState
        let session: InMemoryTerminalSession

        init(window: NSWindow, view: AppTerminalView, state: TerminalViewState, session: InMemoryTerminalSession) {
            self.window = window
            self.view = view
            self.state = state
            self.session = session
        }
    }

    private func host() async throws -> Hosted {
        let session = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = NSView(frame: window.contentLayoutRect)
        let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let state = TerminalViewState(controller: TerminalController())
        view.delegate = state
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
        view.controller = state.controller
        window.contentView?.addSubview(view)
        await awaitTerminalStatePublish(maxTurns: 200) { state.surfaceSize != nil }
        try #require(state.surfaceSize != nil, "no surface in the unit host")
        return Hosted(window: window, view: view, state: state, session: session)
    }

    private func tearDown(_ hosted: Hosted) {
        hosted.view.controller = nil
        hosted.view.removeFromSuperview()
        hosted.window.contentView = nil
    }

    @Test func replayedBellAndNotificationLeaveTheViewStateQuiet() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }

        hosted.session.receiveReplay(Data("\u{07}\u{1B}]9;replayed\u{07}".utf8))
        hosted.session.receive(Data("\u{1B}]2;live title\u{07}".utf8))
        #expect(hosted.session.waitForPendingOutput())
        hosted.state.controller.tick()
        await awaitTerminalStatePublish { hosted.state.title == "live title" }

        #expect(hosted.state.title == "live title")
        #expect(hosted.state.bellCount == 0)
        #expect(hosted.state.lastDesktopNotificationBody == nil)
    }

    @Test func liveBellRightAfterReplayRings() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }

        hosted.session.receiveReplay(Data("\u{1B}]9;replayed\u{07}".utf8))
        hosted.session.receive(Data("\u{07}".utf8))
        #expect(hosted.session.waitForPendingOutput())
        hosted.state.controller.tick()
        await awaitTerminalStatePublish { hosted.state.bellCount == 1 }

        #expect(hosted.state.bellCount == 1)
        #expect(hosted.state.lastDesktopNotificationBody == nil)
    }

    @Test func liveNotificationRightAfterReplayRings() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }

        hosted.session.receiveReplay(Data("\u{07}".utf8))
        hosted.session.receive(Data("\u{1B}]9;live\u{07}".utf8))
        #expect(hosted.session.waitForPendingOutput())
        hosted.state.controller.tick()
        await awaitTerminalStatePublish { hosted.state.lastDesktopNotificationBody == "live" }

        #expect(hosted.state.lastDesktopNotificationBody == "live")
        #expect(hosted.state.bellCount == 0)
    }

    @Test func unseenNotificationAndBellInAReplayPublishOnce() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }

        let seen = "\u{07}\u{1B}]9;old\u{07}"
        let data = Data((seen + "\u{1B}]9;new\u{07}\u{07}").utf8)
        hosted.session.receiveReplay(data, unseenFrom: seen.utf8.count)
        #expect(hosted.session.waitForPendingOutput())
        hosted.state.controller.tick()
        await awaitTerminalStatePublish { hosted.state.bellCount == 1 && hosted.state.lastDesktopNotificationBody == "new" }

        #expect(hosted.state.bellCount == 1)
        #expect(hosted.state.lastDesktopNotificationBody == "new")
    }
}
