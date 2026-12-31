// RemoteNotifyGhosttyTests.swift

import AppKit
@testable import BattyCLICore
@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import GhosttyTerminal
import Testing

/// The bytes `batty notify` writes in a remote terminal, fed to the real
/// libghostty as a remote Tab feeds them.
@MainActor
@Suite(.serialized)
struct RemoteNotifyGhosttyTests {
    private struct Hosted {
        let window: NSWindow
        let view: AppTerminalView
        let state: TerminalViewState
        let session: InMemoryTerminalSession

        func tearDown() {
            view.controller = nil
            view.removeFromSuperview()
            window.contentView = nil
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

    @Test(arguments: [
        ("Tests; passed 👍", "12; of 12\n👨‍👩‍👧‍👦"),
        (String(repeating: "a", count: 63), String(repeating: "b", count: 255)),
        (String(repeating: "語", count: 100), String(repeating: "👍", count: 100)),
        ("Done", ""),
    ])
    func theSequenceArrivesWithTitleAndBody(title: String, body: String) async throws {
        let hosted = try await host()
        defer { hosted.tearDown() }
        let notification = try #require(TerminalNotification(title: title, body: body))

        hosted.session.receive(notification.sequence)
        #expect(hosted.session.waitForPendingOutput())
        hosted.state.controller.tick()
        await awaitTerminalStatePublish { hosted.state.lastDesktopNotificationTitle == notification.title }

        #expect(hosted.state.lastDesktopNotificationTitle == notification.title)
        #expect(hosted.state.lastDesktopNotificationBody == notification.body)
        #expect(hosted.state.bellCount == 0)
    }

    @Test func aReplayOfItStaysQuiet() async throws {
        let hosted = try await host()
        defer { hosted.tearDown() }

        hosted.session.receiveReplay(try #require(TerminalNotification(title: "t", body: "b")).sequence)
        hosted.session.receive(Data("\u{1B}]2;live title\u{07}".utf8))
        #expect(hosted.session.waitForPendingOutput())
        hosted.state.controller.tick()
        await awaitTerminalStatePublish { hosted.state.title == "live title" }

        #expect(hosted.state.title == "live title")
        #expect(hosted.state.lastDesktopNotificationTitle == nil)
        #expect(hosted.state.lastDesktopNotificationBody == nil)
        #expect(hosted.state.bellCount == 0)
    }
}
