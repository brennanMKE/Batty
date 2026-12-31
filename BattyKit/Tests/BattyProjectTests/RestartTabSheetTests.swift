// RestartTabSheetTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import SwiftUI
import Testing

/// The question before a Tab's command runs again (#1135), in a window that is never shown.
@MainActor
struct RestartTabSheetTests {
    private static func request(_ obstacle: RunCommandApproval.Obstacle? = nil) -> RestartTabRequest {
        RestartTabRequest(id: UUID(), restartID: UUID(), tabName: "Server", serverName: "cameron",
                          rows: [ProjectStartupCommandRow(paneIndex: 0, tabIndex: 0, label: "Server", folder: "cameron:/", command: "make serve")], obstacle: obstacle)
    }

    private func window(_ sheet: RestartTabSheet) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: sheet)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    @Test func nothingTakesAClickRightAfterItAppeared() async {
        let clock = TestClock(), ready = AsyncMailbox<Void>()
        var isReady = false
        let sheet = RestartTabSheet(request: Self.request(), onRestart: { _ in }, onCancel: {}, clock: clock, onCanRestart: {
            isReady = true
            ready.put(())
        })
        #expect([sheet.confirmButton(canRestart: false), sheet.withoutButton(canRestart: false)].allSatisfy { !$0.isEnabled })
        #expect([sheet.confirmButton(canRestart: true), sheet.withoutButton(canRestart: true)].allSatisfy { $0.isEnabled })
        let window = window(sheet)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(999)) == 0 && !isReady)
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        #expect(await ready.next() != nil)
        withExtendedLifetime(window) {}
    }

    @Test func returnRunsNothingAndEscapeCancels() async throws {
        for (characters, keyCode, expected) in [("\r", 36, []), ("\u{3}", 76, []), (" ", 49, []), ("r", 15, []), ("\u{1B}", 53, ["cancel"])] as [(String, UInt16, [String])] {
            var answers: [String] = []
            let clock = TestClock(), ready = AsyncMailbox<Void>()
            let window = window(RestartTabSheet(request: Self.request(), onRestart: { answers.append("restart \($0)") }, onCancel: { answers.append("cancel") },
                                                clock: clock, onCanRestart: { ready.put(()) }))
            #expect(await clock.waitForSleepers(1))
            await clock.advance(by: RestartTabSheet.restBeforeRestart)
            #expect(await ready.next() != nil)
            window.contentView?.layoutSubtreeIfNeeded()
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try #require(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)))
            }
            #expect(answers == expected, "\(keyCode)")
        }
    }

    /// For a Tab that never had a terminal.
    @Test func theFirstOneIsCalledStart() {
        func request(_ obstacle: RunCommandApproval.Obstacle? = nil, mayHaveRun: Bool = false) -> RestartTabRequest {
            RestartTabRequest(id: UUID(), restartID: UUID(), tabName: "Server", serverName: "cameron", rows: [], obstacle: obstacle, mayHaveRun: mayHaveRun, isFirst: true)
        }
        #expect(request().title == "Start \u{201C}Server\u{201D} on cameron and run its startup command?" && request(.unseen).title == "Start \u{201C}Server\u{201D} on cameron without its startup command?")
        #expect(request(mayHaveRun: true).notes == ["The last start got no clear answer, so the command may have run already."])
        let sheet = RestartTabSheet(request: request(), onRestart: { _ in }, onCancel: {})
        #expect(sheet.confirmButton(canRestart: true).title == "Start" && sheet.withoutButton(canRestart: true).title == "Start Without Running")
    }

    @Test func aCommandThatCanNotRunIsNotOffered() {
        for obstacle in [RunCommandApproval.Obstacle.unseen, .tabCharacter, .tooLong] {
            var answers: [Bool] = []
            let sheet = RestartTabSheet(request: Self.request(obstacle), onRestart: { answers.append($0) }, onCancel: {})
            #expect(sheet.confirmButton(canRestart: true).identifier == "restart-tab.without-running")
            sheet.confirmButton(canRestart: true).action()
            #expect(answers == [false] && sheet.request.notes.count == 1)
        }
    }
}
