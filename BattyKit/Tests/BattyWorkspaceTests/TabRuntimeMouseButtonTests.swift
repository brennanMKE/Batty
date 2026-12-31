// TabRuntimeMouseButtonTests.swift

import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import GhosttyTerminal
import Testing

/// The wheel button (2) and the side buttons (3, 4) of a mouse, through the
/// real libghostty with a `TabRuntime`'s own configuration. The events are
/// built, never posted: they go only to the test's view.
@MainActor
@Suite(.serialized)
struct TabRuntimeMouseButtonTests {
    /// What the terminal sends to its program.
    private nonisolated final class Sent: @unchecked Sendable {
        private let chunks = AsyncMailbox<Data>()

        func put(_ data: Data) { chunks.put(data) }

        func text(upTo marker: String) async -> String? {
            var data = Data()
            while let chunk = await chunks.next() {
                data.append(chunk)
                let text = String(decoding: data, as: UTF8.self)
                if text.contains(marker) { return text }
            }
            return nil
        }
    }

    /// Has its text at once, so a paste would come before the reply that ends the wait.
    private nonisolated final class ReadyClipboard: TerminalClipboardReader {
        let hasText = true
        func readText(_ completion: @escaping @Sendable (String?) -> Void) { completion("SECRET\nrm -rf x") }
    }

    /// What the program gets when `button` is pressed and released over a
    /// terminal in `modes`. The terminal answers `ESC[5n` after the click, so
    /// that reply is the signal that the click was handled.
    private func sent(clicking button: UInt32, modes: String) async throws -> String {
        let tab = TabRuntime(hostBridgeFactory: .disabled)
        let sent = Sent()
        let session = InMemoryTerminalSession(write: { sent.put($0) }, resize: { _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = NSView(frame: window.contentLayoutRect)
        let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        view.delegate = tab.terminalDelegate
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
        view.controller = tab.terminal.controller
        window.contentView?.addSubview(view)
        defer {
            view.controller = nil
            view.removeFromSuperview()
            window.contentView = nil
        }
        await awaitTerminalStatePublish(maxTurns: 200) { tab.terminal.surfaceSize != nil }
        try #require(tab.terminal.surfaceSize != nil, "no surface in the unit host")

        session.receive(Data(modes.utf8))
        #expect(session.waitForPendingOutput())
        tab.terminal.controller.clipboardReader = ReadyClipboard()
        let down = try event(.otherMouseDown, button: button)
        let up = try event(.otherMouseUp, button: button)
        view.otherMouseDown(with: down)
        view.otherMouseUp(with: up)
        session.receive(Data("\u{1B}[5n".utf8))
        return try #require(await sent.text(upTo: "\u{1B}[0n"))
    }

    /// At `point` in the window. A `CGEvent` counts from the top of the screen
    /// and becomes an `NSEvent` without a window, whose location counts from
    /// the bottom, so the height is measured with a first event. Outside the
    /// view libghostty reports only the release.
    private func event(_ type: CGEventType, button: UInt32, at point: CGPoint = CGPoint(x: 450, y: 300)) throws -> NSEvent {
        let cgButton = try #require(CGMouseButton(rawValue: button))
        func make(_ position: CGPoint) throws -> NSEvent {
            let cgEvent = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: position, mouseButton: cgButton))
            cgEvent.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
            return try #require(NSEvent(cgEvent: cgEvent))
        }
        let height = try make(.zero).locationInWindow.y
        let event = try make(CGPoint(x: point.x, y: height - point.y))
        try #require(event.locationInWindow == point)
        return event
    }

    @Test(arguments: [2, 3, 4] as [UInt32])
    func anExtraMouseButtonSendsNothing(button: UInt32) async throws {
        let sent = try await sent(clicking: button, modes: "\u{1B}[?2004h")
        #expect(sent == "\u{1B}[0n", "\(sent.debugDescription)")
    }

    @Test func aProgramThatAsksForTheMouseGetsTheMiddleButton() async throws {
        let sent = try await sent(clicking: 2, modes: "\u{1B}[?2004h\u{1B}[?1000h\u{1B}[?1006h")
        #expect(sent.contains(/\x1B\[<1;\d+;\d+M/), "\(sent.debugDescription)")
        #expect(sent.contains(/\x1B\[<1;\d+;\d+m/), "\(sent.debugDescription)")
        #expect(!sent.contains("SECRET"), "\(sent.debugDescription)")
    }
}
