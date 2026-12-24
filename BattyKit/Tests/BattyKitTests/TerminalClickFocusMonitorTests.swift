// TerminalClickFocusMonitorTests.swift

import AppKit
import Testing
@testable import BattyKit

/// A press of any mouse button in a terminal moves the Pane focus along with
/// the keyboard (#1280).
@MainActor
struct TerminalClickFocusMonitorTests {

    private final class SheetWindow: NSWindow {
        var shownSheet: NSWindow?
        override var attachedSheet: NSWindow? { shownSheet }
    }

    /// A Session with two terminal Panes side by side, the right one focused.
    /// The views have no controller, so no shell starts.
    @MainActor
    private final class Fixture {
        let store = AppStateStore()
        let tree: SplitTree
        let window = SheetWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let left = HostedTerminalView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        let right = HostedTerminalView(frame: NSRect(x: 200, y: 0, width: 200, height: 200))
        let leftPane: PaneRuntime
        let rightPane: PaneRuntime

        init() throws {
            tree = try #require(store.windows[0].selectedSession).tree
            store.windows[0].focusTerminal = { _ in }
            leftPane = tree.focusedPane
            rightPane = tree.splitFocusedPane(direction: .horizontal)
            window.isReleasedWhenClosed = false
            window.contentView!.addSubview(left)
            window.contentView!.addSubview(right)
            window.makeFirstResponder(right)
            #expect(tree.focusedPaneID == rightPane.id)
            #expect(window.firstResponder === right)
        }

        /// What the app gets of the press. Only the monitor's own code runs:
        /// the event is never sent.
        func press(_ type: NSEvent.EventType, atX x: CGFloat) throws -> NSEvent? {
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 100), modifierFlags: [], timestamp: 0,
                                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            try #require(event.window === window)
            let passed = TerminalClickFocusMonitor.handle(event, tabID: { [self] view in
                view === left ? leftPane.activeTabID : view === right ? rightPane.activeTabID : nil
            }, focusTab: { [self] in store.focusPane(containingTabID: $0) })
            #expect(passed == nil || passed === event)
            return passed
        }

        func done() { window.close() }
    }

    @Test(arguments: [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown])
    func aPressFocusesThePaneAndIsPassedOn(type: NSEvent.EventType) throws {
        let f = try Fixture()
        defer { f.done() }
        #expect(try f.press(type, atX: 100) != nil)
        #expect(f.tree.focusedPaneID == f.leftPane.id)
        #expect(f.window.firstResponder === f.left)
        #expect(try f.press(type, atX: 300) != nil)
        #expect(f.tree.focusedPaneID == f.rightPane.id)
        #expect(f.window.firstResponder === f.right)
    }

    @Test(arguments: [NSEvent.EventType.rightMouseDown, .otherMouseDown])
    func aPressOutsideATerminalChangesNothing(type: NSEvent.EventType) throws {
        let f = try Fixture()
        defer { f.done() }
        f.left.removeFromSuperview()
        #expect(try f.press(type, atX: 100) != nil)
        #expect(f.tree.focusedPaneID == f.rightPane.id)
        #expect(f.window.firstResponder === f.right)
    }

    /// AppKit drops such a press, so the terminal never gets it.
    @Test(arguments: [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown])
    func aPressBehindASheetChangesNothing(type: NSEvent.EventType) throws {
        let f = try Fixture()
        defer { f.done() }
        f.window.shownSheet = NSWindow()
        #expect(try f.press(type, atX: 100) != nil)
        #expect(f.tree.focusedPaneID == f.rightPane.id)
        #expect(f.window.firstResponder === f.right)
    }
}
