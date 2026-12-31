// ProjectChangedSheetTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import SwiftUI
import Testing

/// The question of an Open which start is meant (#1135), in a window that is never shown.
@MainActor
struct ProjectChangedSheetTests {
    private static func request(tabs: Int = 5, hadCommands: Bool = true, ranWithoutCommands: Bool = false) -> ProjectChangedRequest {
        ProjectChangedRequest(id: UUID(), startID: UUID(), projectName: "Batty", serverName: "cameron", tabCount: tabs, hadCommands: hadCommands, ranWithoutCommands: ranWithoutCommands)
    }

    /// Nothing takes a click right after it appeared, ↩ starts nothing at any time, and Escape cancels.
    @Test func keysStartNothing() async throws {
        for (characters, keyCode, expected) in [("\r", 36, []), ("\u{3}", 76, []), (" ", 49, []), ("s", 1, []), ("\u{1B}", 53, ["cancel"])] as [(String, UInt16, [String])] {
            var answers: [String] = [], isReady = false
            let clock = TestClock(), ready = AsyncMailbox<Void>()
            let sheet = ProjectChangedSheet(request: Self.request(), onChoose: { answers.append("saved \($0)") }, onCancel: { answers.append("cancel") }, clock: clock, onCanStart: {
                isReady = true
                ready.put(())
            })
            #expect(!sheet.againButton(canStart: false).isEnabled && !sheet.savedButton(canStart: false).isEnabled)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: sheet)
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: .milliseconds(999)) == 0 && !isReady)
            await clock.advance(by: .milliseconds(1))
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

    @Test func eachButtonIsItsStart() {
        var answers: [Bool] = []
        let sheet = ProjectChangedSheet(request: Self.request(), onChoose: { answers.append($0) }, onCancel: {})
        sheet.againButton(canStart: true).action()
        sheet.savedButton(canStart: true).action()
        #expect(answers == [false, true])
    }

    @Test func whatItSays() {
        #expect(Self.request().title == "\u{201C}Batty\u{201D} was changed since it started on cameron.")
        #expect(Self.request(hadCommands: false, ranWithoutCommands: true).title == "\u{201C}Batty\u{201D} ran on cameron without the startup commands that it has now.")
        let saved = " Start as Saved starts the Project as it is now, without Tabs, names and backgrounds that you didn\u{2019}t save to it."
        #expect(Self.request().text == "Start Again brings back its 5 Tabs with the commands that they had." + saved)
        #expect(Self.request(tabs: 1).text == "Start Again brings back its Tab with the command that it had." + saved)
        #expect(Self.request(hadCommands: false, ranWithoutCommands: true).text == "Start Again brings back its 5 Tabs without commands." + saved)
        #expect(Self.request(tabs: 1, hadCommands: false, ranWithoutCommands: true).text == "Start Again brings back its Tab without a command." + saved)
        #expect(Self.request(hadCommands: false).text == "Start Again brings back its 5 Tabs in the folder that they had." + saved)
        #expect(Self.request(tabs: 1, hadCommands: false).text == "Start Again brings back its Tab in the folder that it had." + saved)
    }
}
