// MarkActiveTabSeenTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct MarkActiveTabSeenTests {

    @Test func markActiveTabSeenClearsCountsAndEntries() async {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let focused = store.sessions[0]
        let background = store.addSession(title: "Background")!
        store.selectedSessionID = focused.id

        let pane = background.tree.allPanes[0]
        let tab = pane.tabs[0]

        store.ringBell(in: tab)
        store.ringBell(in: tab)

        #expect(tab.unseenBellCount == 2)
        #expect(pane.unseenBellCount == 2)
        #expect(background.unseenBellCount == 2)
        // The two BELs collapse into one row.
        let entryCount = store.bellFeed.entries.count
        #expect(entryCount == 1)

        store.selectedSessionID = background.id
        background.tree.focusedPaneID = pane.id
        pane.activeTabID = tab.id
        store.windows[0].markActiveTabSeen()

        #expect(store.bellFeed.entries.count == entryCount, "marking seen never removes rows (#0556)")

        #expect(tab.unseenBellCount == 0)
        #expect(pane.unseenBellCount == 0)
        #expect(background.unseenBellCount == 0)
        #expect(store.bellFeed.entries.allSatisfy { $0.seen })
    }

    @Test func markActiveTabSeenZeroesCountsWithNoRowBehindThem() async {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let focused = store.sessions[0]
        let background = store.addSession(title: "Background")!
        store.selectedSessionID = focused.id

        let pane = background.tree.allPanes[0]
        let tab = pane.tabs[0]

        // One real bell tick lands on the tab/pane/session aggregates...
        store.ringBell(in: tab)
        #expect(tab.unseenBellCount == 1)

        // ...then its row goes without lowering the counts. The cap can't do
        // that any more (#1161); this pins the guard against drift.
        store.bellFeed.removeEntries(matchingTabIDs: [tab.id])

        #expect(!store.bellFeed.entries.contains { $0.tabID == tab.id })
        #expect(tab.unseenBellCount == 1)

        store.selectedSessionID = background.id
        background.tree.focusedPaneID = pane.id
        pane.activeTabID = tab.id
        store.windows[0].markActiveTabSeen()

        #expect(tab.unseenBellCount == 0)
        #expect(pane.unseenBellCount == 0)
        #expect(background.unseenBellCount == 0)
    }

    @Test func markActiveTabSeenWithNoUnseenIsNoOp() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        let tab = pane.tabs[0]

        #expect(tab.unseenBellCount == 0)
        #expect(pane.unseenBellCount == 0)
        #expect(session.unseenBellCount == 0)

        store.windows[0].markActiveTabSeen()
        store.windows[0].markActiveTabSeen()

        #expect(tab.unseenBellCount == 0)
        #expect(pane.unseenBellCount == 0)
        #expect(session.unseenBellCount == 0)
        #expect(store.bellFeed.entries.isEmpty)
    }

    @Test func markActiveTabSeenLeavesOtherTabsAlone() async {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let focused = store.sessions[0]
        let background = store.addSession(title: "Background")!
        store.selectedSessionID = focused.id

        let pane = background.tree.allPanes[0]
        pane.addTab()
        let firstTab = pane.tabs[0]
        let secondTab = pane.tabs[1]
        pane.activeTabID = firstTab.id

        store.ringBell(in: firstTab)
        store.ringBell(in: secondTab)

        #expect(firstTab.unseenBellCount == 1)
        #expect(secondTab.unseenBellCount == 1)
        #expect(pane.unseenBellCount == 2)
        #expect(background.unseenBellCount == 2)
        let entryCount = store.bellFeed.entries.count
        #expect(entryCount == 2)

        store.selectedSessionID = background.id
        background.tree.focusedPaneID = pane.id
        pane.activeTabID = firstTab.id
        store.windows[0].markActiveTabSeen()

        #expect(store.bellFeed.entries.count == entryCount, "marking seen never removes rows (#0556)")

        #expect(firstTab.unseenBellCount == 0)
        #expect(secondTab.unseenBellCount == 1)
        #expect(pane.unseenBellCount == 1)
        #expect(background.unseenBellCount == 1)
    }
}
