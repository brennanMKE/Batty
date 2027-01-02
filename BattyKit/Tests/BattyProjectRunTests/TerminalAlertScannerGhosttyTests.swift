// TerminalAlertScannerGhosttyTests.swift

import AppKit
@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import GhosttyTerminal
import HostProtocol
import Testing

/// `TerminalAlertScanner` against the real libghostty: the same bytes give the
/// same alerts. Ghostty swallows an alert that follows another of its kind
/// too soon, so each output gets its own surface and app, and what is compared
/// is whether it rang and its first notification.
@MainActor
@Suite(.serialized)
struct TerminalAlertScannerGhosttyTests {
    private struct Heard: Equatable {
        var rang = false
        var title: String?
        var body: String?
    }

    private func ghostty(_ output: Data) async throws -> Heard {
        let session = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = NSView(frame: window.contentLayoutRect)
        let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let state = TerminalViewState(controller: TerminalController())
        view.delegate = state
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
        view.controller = state.controller
        window.contentView?.addSubview(view)
        defer {
            view.controller = nil
            view.removeFromSuperview()
            window.contentView = nil
        }
        await awaitTerminalStatePublish(maxTurns: 200) { state.surfaceSize != nil }
        try #require(state.surfaceSize != nil, "no surface in the unit host")

        // CAN ends whatever the output leaves open without completing it.
        session.receive(output + Data("\u{18}\u{1B}]2;all parsed\u{07}".utf8))
        #expect(session.waitForPendingOutput())
        state.controller.tick()
        await awaitTerminalStatePublish { state.title == "all parsed" }
        return Heard(rang: state.bellCount > 0, title: state.lastDesktopNotificationTitle, body: state.lastDesktopNotificationBody)
    }

    /// Also returns where the first notification ends.
    private func scanner(_ output: Data) -> (heard: Heard, end: Int?) {
        var scanner = TerminalAlertScanner()
        var heard = Heard()
        var end: Int?
        scanner.feed(output) { alert, offset in
            switch alert {
            case .bell: heard.rang = true
            case let .notification(title, body):
                guard end == nil else { return }
                (heard.title, heard.body, end) = (title, body, Int(offset))
            }
        }
        return (heard, end)
    }

    @Test(.enabled(if: SlowTests.enabled, "slow: run with ./build.sh unit --full"), arguments: TerminalAlertCase.all)
    func ghosttyHearsTheSame(_ example: TerminalAlertCase) async throws {
        let output = Data(example.bytes)
        #expect(try await ghostty(output) == scanner(output).heard)
    }

    @Test(.enabled(if: SlowTests.enabled, "slow: run with ./build.sh unit --full"), arguments: SeededBytes.comparedSeeds)
    func ghosttyHearsTheSameInHostileBytes(_ seed: UInt64) async throws {
        var random = SeededBytes(seed: seed)
        var output = random.output(tokens: 16)
        // A second notification is swallowed only when it is quick enough.
        if let end = scanner(output).end { output = output.prefix(end) }
        #expect(try await ghostty(output) == scanner(output).heard, "\(output.map { String($0, radix: 16) }.joined(separator: " "))")
    }
}
