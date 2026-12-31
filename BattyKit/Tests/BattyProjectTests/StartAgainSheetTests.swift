// StartAgainSheetTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import SwiftUI
import Testing

/// The question before a lost Project's commands run again (#1135), in a window that is never shown.
@MainActor
struct StartAgainSheetTests {
    private static func request(_ obstacle: RunCommandApproval.Obstacle? = nil, tabs: Int = 5, unshown: Int = 0, commands: Int = 3, mayHaveRun: Bool = false) -> StartAgainRequest {
        StartAgainRequest(id: UUID(), startID: UUID(), projectName: "Batty", serverName: "cameron", tabCount: tabs, unshownCount: unshown, commandCount: commands,
                          rows: [ProjectStartupCommandRow(paneIndex: 0, tabIndex: 0, label: "Server", folder: "cameron:/", command: "make serve")],
                          obstacle: obstacle, mayHaveRun: mayHaveRun)
    }

    private func window(_ sheet: StartAgainSheet) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: sheet)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    @Test func nothingTakesAClickRightAfterItAppeared() async {
        let clock = TestClock(), ready = AsyncMailbox<Void>()
        var isReady = false
        let sheet = StartAgainSheet(request: Self.request(), onStart: { _ in }, onCancel: {}, clock: clock, onCanStart: {
            isReady = true
            ready.put(())
        })
        #expect([sheet.confirmButton(canStart: false), sheet.withoutButton(canStart: false)].allSatisfy { !$0.isEnabled })
        #expect([sheet.confirmButton(canStart: true), sheet.withoutButton(canStart: true)].allSatisfy { $0.isEnabled })
        let window = window(sheet)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(999)) == 0 && !isReady)
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        #expect(await ready.next() != nil)
        withExtendedLifetime(window) {}
    }

    @Test func returnRunsNothingAndEscapeCancels() async throws {
        for (characters, keyCode, expected) in [("\r", 36, []), ("\u{3}", 76, []), (" ", 49, []), ("s", 1, []), ("\u{1B}", 53, ["cancel"])] as [(String, UInt16, [String])] {
            var answers: [String] = []
            let clock = TestClock(), ready = AsyncMailbox<Void>()
            let window = window(StartAgainSheet(request: Self.request(), onStart: { answers.append("start \($0)") }, onCancel: { answers.append("cancel") },
                                                clock: clock, onCanStart: { ready.put(()) }))
            #expect(await clock.waitForSleepers(1))
            await clock.advance(by: StartAgainSheet.restBeforeStart)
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

    @Test func commandsThatCanNotRunAreNotOffered() {
        for obstacle in [RunCommandApproval.Obstacle.unseen, .tabCharacter, .tooLong] {
            var answers: [Bool] = []
            let sheet = StartAgainSheet(request: Self.request(obstacle), onStart: { answers.append($0) }, onCancel: {})
            #expect(sheet.confirmButton(canStart: true).identifier == "start-again.without-running")
            sheet.confirmButton(canStart: true).action()
            #expect(answers == [false] && sheet.request.notes.count == 2)
        }
    }

    @Test func whatItSays() {
        #expect(Self.request().title == "Start \u{201C}Batty\u{201D} again on cameron and run 3 startup commands?")
        #expect(Self.request(commands: 1).title == "Start \u{201C}Batty\u{201D} again on cameron and run its startup command?")
        #expect(Self.request(.unseen).title == "Start \u{201C}Batty\u{201D} again on cameron without its startup commands?")
        #expect(Self.request(.unseen, commands: 1).title == "Start \u{201C}Batty\u{201D} again on cameron without its startup command?")
        #expect(Self.request().notes == ["All 5 Tabs come back in their places. What ran in them and their output are gone."])
        #expect(Self.request(tabs: 1).notes == ["Its Tab comes back in its place. What ran in it and its output are gone."])
        // Not "in their places": Batty doesn't know where those were.
        #expect(Self.request(unshown: 2).notes == ["All 5 Tabs come back. What ran in them and their output are gone.",
                                                   "2 of them aren't open here now, and come back at the end of the first terminal Pane."])
        #expect(Self.request(unshown: 1).notes.last == "1 of them isn't open here now, and comes back at the end of the first terminal Pane.")
        #expect(Self.request(tabs: 1, unshown: 1).notes == ["Its Tab comes back. What ran in it and its output are gone."])
        #expect(Self.request(mayHaveRun: true).notes.last == "The last start got no clear answer, so the commands may have run already.")
        #expect(Self.request(.tabCharacter).notes.last == "A command has a tab character, which can't be typed on cameron, so Batty runs none of them.")
    }
}
