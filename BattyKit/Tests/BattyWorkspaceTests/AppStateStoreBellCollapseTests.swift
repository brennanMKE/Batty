// AppStateStoreBellCollapseTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// #0298 end-to-end: `AppStateStore.recordBell` / `recordDesktopNotification`
/// / `recordCLINotification` all route new entries through
/// `BellFeedStore.recordOrCollapse` (the matching rule itself is covered in
/// isolation by `BellFeedCollapseTests`). These tests exercise the real
/// store methods to prove the two things `BellFeedCollapseTests` cannot:
/// a collapsed repeat never reaches `notifier.post` (no re-posted system
/// notification), and it still lands in the #0297 decision history with
/// `outcome=suppressed:collapsedIntoUnread` so the export never silently
/// drops a bell.
///
/// `SpyBellNotifier` is defined in `SessionMuteTests.swift` (internal to
/// this test target).
@MainActor
struct AppStateStoreBellCollapseTests {

    @Test func collapsedRepeatDoesNotRepostASystemNotification() {
        let notifier = SpyBellNotifier()
        let store = AppStateStore(notifier: notifier)
        store.isBattyActiveProvider = { false }
        let session = store.addSession(title: "Background")!
        store.selectedSessionID = store.sessions[0].id
        let tabID = session.focusedPaneAnyKind.activeTabID

        store.recordCLINotification(tabID: tabID, title: "Claude is waiting for your input", body: nil, playSound: false)
        store.recordCLINotification(tabID: tabID, title: "Claude is waiting for your input", body: nil, playSound: false)

        #expect(store.bellFeed.entries.count == 1, "the repeat must collapse into the existing unread entry, not append a second row")
        #expect(store.bellFeed.entries[0].repeatCount == 2)
        #expect(notifier.postedEntries.count == 1, "the collapsed repeat must not re-post a system notification")
    }

    @Test func collapsedRepeatIsRecordedWithTheCollapsedIntoUnreadOutcome() {
        let notifier = SpyBellNotifier()
        let store = AppStateStore(notifier: notifier)
        store.isBattyActiveProvider = { false }
        let session = store.addSession(title: "Background")!
        store.selectedSessionID = store.sessions[0].id
        let tabID = session.focusedPaneAnyKind.activeTabID

        store.recordCLINotification(tabID: tabID, title: "build failed", body: nil, playSound: false)
        store.recordCLINotification(tabID: tabID, title: "build failed", body: nil, playSound: false)

        #expect(store.bellDecisionHistory.records.count == 2, "the #0297 log must still show two decisions -- the collapse must not vanish from the history")
        #expect(store.bellDecisionHistory.records[0].outcome == .submitted)
        #expect(store.bellDecisionHistory.records[1].outcome == .suppressed(.collapsedIntoUnread))
    }

    @Test func nonRedundantRepeatsBothSubmit() {
        let notifier = SpyBellNotifier()
        let store = AppStateStore(notifier: notifier)
        store.isBattyActiveProvider = { false }
        let session = store.addSession(title: "Background")!
        store.selectedSessionID = store.sessions[0].id
        let tabID = session.focusedPaneAnyKind.activeTabID

        store.recordCLINotification(tabID: tabID, title: "build failed", body: nil, playSound: false)
        store.recordCLINotification(tabID: tabID, title: "tests passed", body: nil, playSound: false)

        #expect(store.bellFeed.entries.count == 2)
        #expect(notifier.postedEntries.count == 2)
        #expect(store.bellDecisionHistory.records.map(\.outcome) == [.submitted, .submitted])
    }

    /// #0298's stated design goal: counters and entries stay consistent by
    /// construction. A collapsed entry represents `repeatCount` raw bell
    /// occurrences; `WindowRuntime.decrementUnseen` must release all of
    /// them when the one row that absorbed them is marked seen via the
    /// feed-click / notification-tap path (`AppStateStore.markBellSeen`),
    /// not just the tab-visit path (`markActiveTabSeen`, which already had
    /// its own residual-reset safety net before this issue).
    @Test func markBellSeenOnACollapsedEntryDecrementsByTheFullRepeatCount() async {
        let notifier = SpyBellNotifier()
        let store = AppStateStore(notifier: notifier)
        store.isBattyActiveProvider = { false }
        let focused = store.sessions[0]
        let background = store.addSession(title: "Background")!
        store.selectedSessionID = focused.id

        let pane = background.tree.allPanes[0]
        let tab = pane.tabs[0]
        store.ringBell(in: tab)
        store.ringBell(in: tab)
        store.ringBell(in: tab)

        #expect(store.bellFeed.entries.count == 1)
        #expect(store.bellFeed.entries[0].repeatCount == 3)
        #expect(tab.unseenBellCount == 3)
        #expect(pane.unseenBellCount == 3)
        #expect(background.unseenBellCount == 3)

        store.markBellSeen(id: store.bellFeed.entries[0].id)

        #expect(tab.unseenBellCount == 0)
        #expect(pane.unseenBellCount == 0)
        #expect(background.unseenBellCount == 0)
    }

    /// `recordBell` loops `for _ in 0..<count` when several BEL ticks
    /// arrive batched in one call (bells rung before the Tab's intake was
    /// wired are flushed as one event).
    /// Each iteration must see the entry the previous iteration just
    /// recorded/collapsed as a live candidate.
    @Test func batchedBellTicksInOneCallCollapseTogether() async {
        let notifier = SpyBellNotifier()
        let store = AppStateStore(notifier: notifier)
        store.isBattyActiveProvider = { false }
        let session = store.addSession(title: "Background")!
        store.selectedSessionID = store.sessions[0].id
        let tab = session.focusedPaneAnyKind.activeTab!

        for _ in 0..<3 { tab.terminalDelegate.terminalDidRingBell() }
        store.wireBellReporting(for: tab)

        #expect(store.bellFeed.entries.count == 1)
        #expect(store.bellFeed.entries[0].repeatCount == 3)
        #expect(notifier.postedEntries.count == 1)
    }

    // MARK: - A front Tab that keeps ringing in the background (#1161)

    private struct Noisy {
        let store: AppStateStore
        let notifier: SpyBellNotifier
        let noisy: TabRuntime
        let waiting: SessionRuntime
        var waitingTab: TabRuntime { waiting.focusedPaneAnyKind.activeTab! }
    }

    /// Batty in the background: `noisy` is the front Tab, `waiting` a Session
    /// behind it.
    private func makeNoisy() -> Noisy {
        let notifier = SpyBellNotifier()
        let store = AppStateStore(notifier: notifier)
        store.isBattyActiveProvider = { false }
        let window = store.windows[0]
        let waiting = window.addSession(title: "waiting")
        window.selectedSessionID = window.sessions[0].id
        return Noisy(store: store, notifier: notifier, noisy: window.sessions[0].focusedPaneAnyKind.activeTab!, waiting: waiting)
    }

    @Test func aNoisyTabDoesNotEraseOtherTabsUnreadRows() {
        let f = makeNoisy()
        f.store.requestDesktopNotification(in: f.waitingTab, title: "", body: "Claude needs your permission")
        #expect(f.store.bellFeed.unseenCount == 1)

        f.store.ringBell(in: f.noisy, times: BellFeedStore.cap)

        #expect(f.store.bellFeed.unseenCount == 1)
        #expect(f.waiting.unseenBellCount == f.store.bellFeed.unseenCount(forSessionID: f.waiting.id))
        #expect(f.notifier.postedEntries.count == 2)
        f.store.markAllBellsSeen()
        #expect(f.waiting.unseenBellCount == 0)
    }

    @Test func aReadRepeatPostsOneBanner() {
        let f = makeNoisy()
        for _ in 0..<3 { f.store.requestDesktopNotification(in: f.noisy, title: "", body: "waiting") }
        #expect(f.store.bellFeed.entries.map(\.repeatCount) == [3])
        #expect(f.store.bellFeed.entries.first?.seen == true)
        #expect(f.notifier.postedEntries.count == 1)
        #expect(f.store.bellDecisionHistory.records.map(\.outcome)
            == [.submitted, .suppressed(.collapsedIntoRead), .suppressed(.collapsedIntoRead)])
        #expect(f.noisy.unseenBellCount == 0)
    }

    @Test func theSameTextAfterAReturnPostsAgain() {
        let f = makeNoisy()
        f.store.requestDesktopNotification(in: f.noisy, title: "", body: "waiting")
        // What a return to the Window runs (`noteUserLooked(at:)`).
        f.store.windows[0].markFrontTabBellsSeen()
        f.store.requestDesktopNotification(in: f.noisy, title: "", body: "waiting")
        #expect(f.store.bellFeed.entries.count == 2)
        #expect(f.notifier.postedEntries.count == 2)
    }

    @Test func evictionLowersTheBadges() {
        let f = makeNoisy()
        let window = f.store.windows[0]
        let pane = f.waiting.focusedPaneAnyKind
        f.store.ringBell(in: f.waitingTab, times: 3)
        #expect(f.store.bellFeed.entries.map(\.repeatCount) == [3])
        for n in 0..<BellFeedStore.cap {
            f.store.requestDesktopNotification(in: f.waitingTab, title: "", body: "text \(n)")
        }
        #expect(!f.store.bellFeed.entries.contains { $0.message == nil }, "precondition: the row of three is gone")
        #expect(f.waitingTab.unseenBellCount == BellFeedStore.cap)
        #expect(pane.unseenBellCount == BellFeedStore.cap)
        #expect(f.waiting.unseenBellCount == BellFeedStore.cap)
        #expect(window.sessions[0].unseenBellCount == 0)
    }

    @Test func markAllReadClearsEveryBadge() {
        let f = makeNoisy()
        f.store.ringBell(in: f.waitingTab, times: 3)
        // Counts with no row behind them.
        f.waitingTab.unseenBellCount += 2
        f.waiting.focusedPaneAnyKind.unseenBellCount += 2
        f.waiting.unseenBellCount += 2
        f.store.markAllBellsSeen()
        #expect(f.waitingTab.unseenBellCount == 0)
        #expect(f.waiting.focusedPaneAnyKind.unseenBellCount == 0)
        #expect(f.waiting.unseenBellCount == 0)
    }

    /// A click on a read row must not take other Tabs' counts with it.
    @Test func markingAReadRowReadKeepsTheUnreadCounts() throws {
        let f = makeNoisy()
        let sibling = try #require(f.store.windows[0].sessions.first?.focusedPaneAnyKind.addTab())
        f.store.windows[0].sessions[0].focusedPaneAnyKind.activeTabID = f.noisy.id
        f.store.ringBell(in: f.noisy, times: 5)
        f.store.requestDesktopNotification(in: sibling, title: "", body: "Claude needs your permission")
        let read = try #require(f.store.bellFeed.entries.first { $0.seen })
        f.store.markBellSeen(id: read.id)
        #expect(f.store.windows[0].sessions[0].unseenBellCount == 1)
    }
}
