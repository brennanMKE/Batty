// EndProjectSheetTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import SwiftUI
import Testing

/// The question before a Project ends (#1022), in a window that is never shown.
@MainActor
struct EndProjectSheetTests {
    private static func request(rows: Int = 3, unsaved: Int = 0) -> EndProjectRequest {
        EndProjectRequest(id: UUID(), endID: UUID(), summary: ProjectEndSummary(
            project: "Batty", server: "cameron", runID: "run", revision: 1,
            rows: (1...rows).map { .init(id: "t\($0)", slot: "s\($0)", name: "Tab \($0)", activity: .running("npm run dev")) }, staying: [], hidden: 0, unsavedTabs: unsaved), reason: .asked)
    }

    private func window(_ sheet: EndProjectSheet) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: sheet)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    /// The first click can be one that was meant for what was there before. A window that isn't on
    /// screen takes no clicks, so this looks at the button.
    @Test func endTakesNoClickRightAfterItAppeared() async {
        let clock = TestClock(), ready = AsyncMailbox<Void>()
        var isReady = false
        let sheet = EndProjectSheet(request: Self.request(), onConfirm: {}, onCancel: {}, clock: clock, onCanEnd: {
            isReady = true
            ready.put(())
        })
        #expect(!sheet.confirmButton(canEnd: false).isEnabled && sheet.confirmButton(canEnd: true).isEnabled)
        let window = window(sheet)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(999)) == 0 && !isReady)
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        #expect(await ready.next() != nil)
        withExtendedLifetime(window) {}
    }

    /// Once End works.
    private func answers(to characters: String, _ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = []) async throws -> [String] {
        var answers: [String] = []
        let clock = TestClock(), ready = AsyncMailbox<Void>()
        let window = window(EndProjectSheet(request: Self.request(unsaved: 2), onConfirm: { answers.append("end") }, onCancel: { answers.append("cancel") },
                                            onUpdateProject: { answers.append("update") },
                                            clock: clock, onCanEnd: { ready.put(()) }))
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: EndProjectSheet.restBeforeEnd)
        #expect(await ready.next() != nil)
        window.contentView?.layoutSubtreeIfNeeded()
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            window.sendEvent(try #require(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)))
        }
        return answers
    }

    /// Whatever was meant for a terminal.
    @Test func returnEndsNothing() async throws {
        let keys: [(String, UInt16, NSEvent.ModifierFlags)] = [("\r", 36, []), ("\r", 36, .command), ("\u{3}", 76, []), (" ", 49, []), ("y", 16, []), ("e", 14, []), ("\t", 48, [])]
        for (characters, keyCode, flags) in keys { #expect(try await answers(to: characters, keyCode, flags).isEmpty, "\(keyCode)") }
    }

    @Test func escapeCancels() async throws {
        #expect(try await answers(to: "\u{1B}", 53) == ["cancel"])
    }

    @Test func sevenRowsScroll() {
        func scrolls(_ view: NSView) -> Bool { view is NSScrollView || view.subviews.contains(where: scrolls) }
        func shown(_ rows: Int) -> (scrolls: Bool, height: CGFloat) {
            let window = window(EndProjectSheet(request: Self.request(rows: rows), onConfirm: {}, onCancel: {}))
            let view = window.contentView!
            return (scrolls(view), view.fittingSize.height)
        }
        #expect(!shown(6).scrolls && shown(7).scrolls)
        #expect(shown(7).height == shown(60).height && shown(3).height < shown(6).height)
    }
}
