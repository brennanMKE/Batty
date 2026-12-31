// ReplayAlertGhosttyTests.swift

import AppKit
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import GhosttyTerminal
import HostProtocol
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

    private func host(write: @escaping @Sendable (Data) -> Void = { _ in }) async throws -> Hosted {
        let session = InMemoryTerminalSession(write: write, resize: { _ in })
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

    /// What BattyHost sends for a terminal that printed `stream`.
    private func helperReplay(of stream: String) -> Data {
        var tracker = OutputModeTracker()
        tracker.feed(Data(stream.utf8))
        return tracker.replay(of: Data(stream.utf8))
    }

    private static let history = (1 ... 200).map { "row\($0)." }.joined(separator: "\r\n") + "\r\n$ vim\r\n"

    @Test func leavingTheProgramAfterAReplayShowsTheOldScreen() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }
        let replay = helperReplay(of: Self.history + "\u{1B}[?1049h\u{1B}[HEDITOR")

        hosted.session.receiveReplay(replay)
        #expect(hosted.session.waitForPendingOutput())
        let program = try #require(hosted.state.surface?.readScreenText())
        #expect(program.contains("EDITOR"))
        #expect(!program.contains("row200."))

        // A reconnect draws it again from a reset, over the program's screen.
        hosted.session.receiveReplay(Data("\u{1B}c".utf8) + replay)
        hosted.session.receive(Data("\u{1B}[?1049l$ next".utf8))
        #expect(hosted.session.waitForPendingOutput())
        let lines = try #require(hosted.state.surface?.readScreenText()).components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        #expect(lines == (1 ... 200).map { "row\($0)." } + ["$ vim", "$ next"])
    }

    @Test func theHistoryBeforeAProgramReplaysQuietly() async throws {
        let (replies, continuation) = AsyncStream.makeStream(of: String.self)
        let hosted = try await host { continuation.yield(String(decoding: $0, as: UTF8.self)) }
        defer { tearDown(hosted) }

        hosted.session.receiveReplay(helperReplay(of: "\u{07}\u{1B}]9;replayed\u{07}\u{1B}[c\u{1B}[6n\r\n$ vim\r\n\u{1B}[?1049hEDITOR"))
        // The surface answers in order, so its first answer is to the live query.
        hosted.session.receive(Data("\u{1B}]2;live title\u{07}\u{1B}[?1049$p".utf8))
        #expect(hosted.session.waitForPendingOutput())
        hosted.state.controller.tick()
        await awaitTerminalStatePublish { hosted.state.title == "live title" }

        #expect(hosted.state.title == "live title")
        #expect(hosted.state.bellCount == 0)
        #expect(hosted.state.lastDesktopNotificationBody == nil)
        let first = await awaitBoundedValue { await replies.first { _ in true } }
        #expect(first == "\u{1B}[?1049;1$y")
    }

    /// An old copy must not replace what the user has copied since. Any use of
    /// the clipboard fails the test (`GeneralPasteboardGuard`).
    @Test func aReplayedCopyLeavesTheClipboardAlone() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }
        let copy = "\u{1B}]52;c;b2xk\u{07}\u{1B}]1337;Copy=:b2xk\u{07}"

        hosted.session.receiveReplay(helperReplay(of: copy + "$ vim\r\n\u{1B}[?1049h" + copy + "EDITOR"))
        hosted.session.receive(Data("\u{1B}]2;live title\u{07}".utf8))
        #expect(hosted.session.waitForPendingOutput())
        hosted.state.controller.tick()
        await awaitTerminalStatePublish { hosted.state.title == "live title" }

        #expect(hosted.state.title == "live title")
        #expect(hosted.state.surface?.readScreenText()?.contains("EDITOR") == true)
    }
}
