// SidebarPaneRowTests.swift

import AppKit
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// A Pane's row in the real Sidebar.
@MainActor
struct SidebarPaneRowTests {
    @Test func aPaneHiddenByTheCLIGetsARowThatShowsItAgain() async throws {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let store = AppStateStore(preferences: testDefaults.defaults)
        let fixture = SessionDetailFixture(store: store) { store, window in
            store.splitPane(id: window.sessions[0].focusedPaneAnyKind.id, direction: .horizontal)
        }
        defer { fixture.tearDown() }
        await fixture.probe.settleConverged()
        await fixture.probe.settleConverged()
        let outline = try #require(fixture.probe.allViews().compactMap { $0 as? SessionSidebarOutlineView }.first)
        let shown = store.sessions[0].tree.allPanes[0], hidden = store.sessions[0].tree.allPanes[1]
        /// The eye is the last button of a Pane's row.
        func eye(_ row: Int) -> NSControl? {
            guard row < outline.numberOfRows, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) else { return nil }
            return cell.subviews.compactMap { $0 as? NSControl }.max { $0.frame.minX < $1.frame.minX }
        }
        #expect(outline.numberOfRows == 1, "the list of Panes starts closed")
        #expect(store.hidePaneForXPC(id: hidden.id) == .hidden)
        await fixture.probe.pump(until: { outline.numberOfRows == 3 && eye(1)?.isEnabled == false && eye(2)?.isEnabled == true })
        #expect(eye(1)?.isEnabled == false, "the only visible Pane can't be hidden")

        try #require(eye(2)).performClick(nil)
        #expect(!hidden.isHidden)
        #expect(!shown.isHidden)
        await fixture.probe.pump(until: { eye(1)?.isEnabled == true })
        try #require(eye(2)).performClick(nil)
        #expect(hidden.isHidden)
    }
}
