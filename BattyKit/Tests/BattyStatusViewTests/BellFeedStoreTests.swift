// BellFeedStoreTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct BellFeedStoreTests {

    private func makeEntry(
        sessionID: UUID = UUID(),
        paneID: UUID = UUID(),
        tabID: UUID = UUID(),
        seen: Bool = false,
        timestamp: Date = Date()
    ) -> BellFeedEntry {
        BellFeedEntry(
            timestamp: timestamp,
            windowID: UUID(),
            sessionID: sessionID,
            paneID: paneID,
            tabID: tabID,
            surfaceID: UUID(),
            message: nil,
            seen: seen
        )
    }

    @Test func recordPrependsNewestFirst() {
        let store = BellFeedStore()
        let older = makeEntry(timestamp: Date(timeIntervalSince1970: 100))
        let newer = makeEntry(timestamp: Date(timeIntervalSince1970: 200))
        store.record(older)
        store.record(newer)
        #expect(store.entries.first?.id == newer.id)
        #expect(store.entries.last?.id == older.id)
    }

    @Test func rowCountsMatchingTabIDsCountsReadAndUnreadRowsOfThoseTabsOnly() {
        let store = BellFeedStore()
        let tabA = UUID()
        let tabB = UUID()
        store.record(makeEntry(tabID: tabA))
        store.record(makeEntry(tabID: tabA, seen: true))
        store.record(makeEntry(tabID: tabB))
        store.record(makeEntry())
        let counts = store.rowCounts(matchingTabIDs: [tabA, tabB])
        #expect(counts.total == 3)
        #expect(counts.unread == 2)
        let none = store.rowCounts(matchingTabIDs: [UUID()])
        #expect(none.total == 0)
        #expect(none.unread == 0)
    }

    @Test func recordCapsAt200Entries() {
        let store = BellFeedStore()
        for _ in 0..<(BellFeedStore.cap + 5) {
            store.record(makeEntry())
        }
        #expect(store.entries.count == BellFeedStore.cap)
    }

    @Test func markSeenFlipsTheEntry() {
        let store = BellFeedStore()
        let entry = makeEntry()
        store.record(entry)
        let result = store.markSeen(id: entry.id)
        #expect(result?.seen == true)
        #expect(store.entries.first?.seen == true)
    }

    @Test func markAllSeenReturnsOnlyTouchedEntries() {
        let store = BellFeedStore()
        let alreadySeen = makeEntry(seen: true)
        let unseen = makeEntry(seen: false)
        store.record(alreadySeen)
        store.record(unseen)
        let touched = store.markAllSeen()
        #expect(touched.count == 1)
        #expect(touched.first?.id == unseen.id)
    }

    @Test func unseenCountByTabFiltersCorrectly() {
        let store = BellFeedStore()
        let tabA = UUID()
        let tabB = UUID()
        store.record(makeEntry(tabID: tabA))
        store.record(makeEntry(tabID: tabA))
        store.record(makeEntry(tabID: tabB))
        store.record(makeEntry(tabID: tabA, seen: true))
        #expect(store.unseenCount(forTabID: tabA) == 2)
        #expect(store.unseenCount(forTabID: tabB) == 1)
    }

    // MARK: - The cap

    private func time(_ seconds: Int) -> Date { Date(timeIntervalSince1970: 1_000_000 + TimeInterval(seconds)) }

    @Test func readRowsAreEvictedBeforeUnreadOnes() {
        let store = BellFeedStore()
        let waiting = makeEntry(timestamp: time(0))
        store.record(waiting)
        let read = (1..<BellFeedStore.cap).map { makeEntry(seen: true, timestamp: time($0)) }
        read.forEach { store.record($0) }

        store.record(makeEntry(timestamp: time(1_000)))
        store.record(makeEntry(seen: true, timestamp: time(1_001)))

        #expect(store.entries.count == BellFeedStore.cap)
        #expect(store.entries.last?.id == waiting.id)
        #expect(!store.entries.contains { $0.id == read[0].id || $0.id == read[1].id }, "the oldest read rows go")
        #expect(store.entries.contains { $0.id == read[2].id })
    }

    @Test func aChattyTabEvictsItsOwnRows() {
        let store = BellFeedStore()
        let waiting = makeEntry(timestamp: time(0))
        store.record(waiting)
        let chatty = UUID()
        let rows = (1...BellFeedStore.cap).map { makeEntry(tabID: chatty, timestamp: time($0)) }
        rows.forEach { store.record($0) }

        #expect(store.entries.count == BellFeedStore.cap)
        #expect(store.entries.last?.id == waiting.id)
        #expect(!store.entries.contains { $0.id == rows[0].id })
        #expect(store.entries.contains { $0.id == rows[1].id })
    }

    @Test func theNewRowIsNeverEvicted() {
        let store = BellFeedStore()
        let first = makeEntry(timestamp: time(1))
        store.record(first)
        for n in 2...BellFeedStore.cap { store.record(makeEntry(timestamp: time(n))) }

        // The only read row, and the oldest of all.
        let new = makeEntry(seen: true, timestamp: time(0))
        store.record(new)

        #expect(store.entries.count == BellFeedStore.cap)
        #expect(store.entries.first?.id == new.id)
        #expect(!store.entries.contains { $0.id == first.id })
    }

    @Test func evictedUnreadRowsAreReported() {
        let store = BellFeedStore()
        var unread: [UUID] = [], removed: [UUID] = []
        store.onUnreadEvicted = { unread += $0.map(\.id) }
        store.onEntriesRemoved = { removed += $0 }
        let read = makeEntry(seen: true, timestamp: time(0))
        let oldest = makeEntry(timestamp: time(1))
        store.record(read)
        store.record(oldest)
        for n in 2...BellFeedStore.cap { store.record(makeEntry(timestamp: time(n))) }
        #expect(removed == [read.id])
        #expect(unread.isEmpty)

        store.record(makeEntry(timestamp: time(1_000)))
        #expect(removed == [read.id, oldest.id])
        #expect(unread == [oldest.id])
    }

    @Test func aFeedLoadedOverTheCapKeepsUnreadRows() {
        let waiting = makeEntry(timestamp: time(0))
        let read = (1...BellFeedStore.cap + 4).map { makeEntry(seen: true, timestamp: time($0)) }
        let store = BellFeedStore(entries: [waiting] + read)
        #expect(store.entries.count == BellFeedStore.cap)
        #expect(store.entries.last?.id == waiting.id)
        #expect(store.entries.first?.id == read.last?.id)
        #expect(store.unseenCount == 1)
    }
}

@MainActor
struct AppStateStoreBellRoutingTests {

    @Test func bellFromFocusedTabRecordsButLeavesUnseenAlone() async {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        let tab = pane.tabs[0]

        store.ringBell(in: tab)

        #expect(store.bellFeed.entries.count == 1)
        #expect(store.bellFeed.entries.first?.seen == true)
        #expect(tab.unseenBellCount == 0)
        #expect(pane.unseenBellCount == 0)
        #expect(session.unseenBellCount == 0)
    }

    @Test func bellFromUnfocusedTabIncrementsAllLevels() async {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let focusedSession = store.sessions[0]
        let backgroundSession = store.addSession(title: "Background")!
        store.selectedSessionID = focusedSession.id

        let pane = backgroundSession.tree.allPanes[0]
        let tab = pane.tabs[0]

        store.ringBell(in: tab)

        #expect(store.bellFeed.entries.count == 1)
        #expect(store.bellFeed.entries.first?.seen == false)
        #expect(tab.unseenBellCount == 1)
        #expect(pane.unseenBellCount == 1)
        #expect(backgroundSession.unseenBellCount == 1)
        #expect(focusedSession.unseenBellCount == 0)
    }

    @Test func markBellSeenDecrementsAllLevels() async {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let focusedSession = store.sessions[0]
        let backgroundSession = store.addSession()!
        store.selectedSessionID = focusedSession.id

        let pane = backgroundSession.tree.allPanes[0]
        let tab = pane.tabs[0]

        store.ringBell(in: tab)
        #expect(store.bellFeed.entries.first != nil)
        let entryID = store.bellFeed.entries[0].id

        store.markBellSeen(id: entryID)

        #expect(tab.unseenBellCount == 0)
        #expect(pane.unseenBellCount == 0)
        #expect(backgroundSession.unseenBellCount == 0)
    }

    @Test func markAllBellsSeenZerosCounters() async {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let focusedSession = store.sessions[0]
        let backgroundSession = store.addSession()!
        store.selectedSessionID = focusedSession.id

        let pane = backgroundSession.tree.allPanes[0]
        let tab = pane.tabs[0]

        store.ringBell(in: tab)
        store.ringBell(in: tab)

        #expect(tab.unseenBellCount == 2)

        store.markAllBellsSeen()
        #expect(tab.unseenBellCount == 0)
        #expect(pane.unseenBellCount == 0)
        #expect(backgroundSession.unseenBellCount == 0)
    }

    @Test func desktopNotificationCarriesMessageThroughEntry() async {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        let tab = pane.tabs[0]
        store.selectedSessionID = nil

        store.requestDesktopNotification(in: tab, title: "Build", body: "OK")

        #expect(store.bellFeed.entries.first != nil)
        #expect(store.bellFeed.entries.first?.message == "Build: OK")
        #expect(store.bellFeed.entries.first?.seen == false)
        #expect(tab.unseenBellCount == 1)
    }

    @Test func jumpToBellEntrySelectsSessionPaneAndTab() async {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let focused = store.sessions[0]
        let target = store.addSession()!
        store.selectedSessionID = focused.id

        let pane = target.tree.allPanes[0]
        target.focusedPaneAnyKind.addTab()
        let secondaryTab = pane.tabs.last!
        pane.activeTabID = pane.tabs[0].id

        store.ringBell(in: secondaryTab)
        #expect(store.bellFeed.entries.first != nil)
        let entry = store.bellFeed.entries[0]

        store.jumpToBellEntry(entry)

        #expect(store.selectedSessionID == target.id)
        #expect(target.tree.focusedPaneID == pane.id)
        #expect(pane.activeTabID == secondaryTab.id)
        #expect(store.bellFeed.entries.isEmpty)
    }
}

private nonisolated final class AggregateChangeFlag: @unchecked Sendable {
    var fired = false
}

extension BellFeedStoreTests {

    private func track(_ read: @escaping () -> Void) -> AggregateChangeFlag {
        let flag = AggregateChangeFlag()
        withObservationTracking(read) { flag.fired = true }
        return flag
    }

    private func expectConsistent(_ store: BellFeedStore) {
        #expect(store.unseenCount == store.entries.filter { !$0.seen }.count)
        #expect(store.readCount == store.entries.filter(\.seen).count)
    }

    @Test func collapsingARepeatedBellDoesNotNotifyUnseenCountReaders() {
        let store = BellFeedStore()
        let tab = UUID()
        store.recordOrCollapse(makeEntry(tabID: tab))
        let flag = track { _ = store.unseenCount }
        let outcome = store.recordOrCollapse(makeEntry(tabID: tab))
        guard case .collapsed = outcome else {
            Issue.record("expected a collapse, got \(outcome)")
            return
        }
        #expect(store.unseenCount == 1)
        #expect(!flag.fired)
    }

    @Test func aiSummaryArrivalDoesNotNotifyUnseenCountReaders() {
        let store = BellFeedStore()
        let first = makeEntry()
        store.record(first)
        store.record(makeEntry())
        let flag = track { _ = store.unseenCount }
        store.updateSummary("s", forEntryID: first.id)
        #expect(!flag.fired)
        #expect(store.unseenCount == 2)
    }

    @Test func markingSeenUpdatesUnseenCount() {
        let store = BellFeedStore()
        let a = makeEntry(), b = makeEntry(), c = makeEntry()
        store.record(makeEntry(seen: true))
        store.record(a); store.record(b); store.record(c)
        #expect(store.unseenCount == 3)
        let flag = track { _ = store.unseenCount }
        _ = store.markSeen(id: a.id)
        #expect(flag.fired)
        #expect(store.unseenCount == 2)
        let again = track { _ = store.unseenCount }
        _ = store.markSeen(id: a.id)
        #expect(!again.fired)
        #expect(store.unseenCount == 2)
        store.markAllSeen()
        #expect(store.unseenCount == 0)
    }

    @Test func aggregatesMatchAScanAfterEveryMutator() {
        let store = BellFeedStore()
        let tab = UUID()
        let session = UUID()
        let first = makeEntry(tabID: tab)
        store.record(first)
        expectConsistent(store)
        store.recordOrCollapse(makeEntry(tabID: tab))
        expectConsistent(store)
        store.recordOrCollapse(makeEntry())
        expectConsistent(store)
        store.record(makeEntry(sessionID: session))
        expectConsistent(store)
        store.updateSummary("s", forEntryID: first.id)
        expectConsistent(store)
        _ = store.markSeen(id: first.id)
        expectConsistent(store)
        store.removeEntries(matchingTabIDs: [tab])
        expectConsistent(store)
        store.record(makeEntry(sessionID: session))
        var replaced = store.entries[0]
        replaced.seen = true
        store.entries[0] = replaced
        expectConsistent(store)
        store.markAllSeen()
        expectConsistent(store)
        store.record(makeEntry())
        store.removeReadEntries()
        expectConsistent(store)
        for _ in 0...BellFeedStore.cap {
            store.record(makeEntry(sessionID: session))
        }
        expectConsistent(store)
    }

    @Test func removeReadEntriesKeepsUnreadEntries() {
        let readA = makeEntry(seen: true)
        let readB = makeEntry(seen: true)
        let unreadA = makeEntry()
        let unreadB = makeEntry()
        let store = BellFeedStore()
        for entry in [readA, unreadA, readB, unreadB] { store.record(entry) }

        let removed = store.removeReadEntries()

        #expect(Set(removed.map(\.id)) == [readA.id, readB.id])
        #expect(Set(store.entries.map(\.id)) == [unreadA.id, unreadB.id])
    }

    @Test func removeReadEntriesReportsTheRemovedIDs() {
        final class Box { var calls: [Set<UUID>] = [] }
        let box = Box()
        let store = BellFeedStore()
        let read = makeEntry(seen: true)
        store.record(read)
        store.record(makeEntry())
        store.onEntriesRemoved = { box.calls.append($0) }

        store.removeReadEntries()

        #expect(box.calls == [[read.id]])
    }

    @Test func removeReadEntriesWithNothingReadDoesNotNotify() {
        final class Box { var calls: [Set<UUID>] = [] }
        let box = Box()
        let store = BellFeedStore()
        store.record(makeEntry())
        store.record(makeEntry())
        store.onEntriesRemoved = { box.calls.append($0) }
        let flag = track { _ = store.entries }

        let removed = store.removeReadEntries()

        #expect(removed.isEmpty)
        #expect(!flag.fired)
        #expect(store.entries.count == 2)
        #expect(box.calls.isEmpty)
    }

    @Test func readAggregateTracksSeenState() {
        let seeded = BellFeedStore(entries: [makeEntry(seen: true), makeEntry(seen: true), makeEntry()])
        #expect(seeded.readCount == 2)

        let store = BellFeedStore()
        let unread = makeEntry()
        store.record(unread)
        store.record(makeEntry(seen: true))
        let other = makeEntry()
        store.record(other)
        #expect(store.readCount == 1)

        _ = store.markSeen(id: unread.id)
        #expect(store.readCount == 2)

        let summaryFlag = track { _ = store.readCount }
        store.updateSummary("s", forEntryID: unread.id)
        #expect(!summaryFlag.fired)

        store.markAllSeen()
        #expect(store.readCount == 3)

        store.removeReadEntries()
        #expect(store.readCount == 0)
        #expect(store.entries.isEmpty)
    }

    @Test func selectionAfterRemovalKeepsASurvivingRow() {
        let a = UUID(), b = UUID()
        #expect(ReadStateHeaderActions.selection(b, afterRemovalIn: [a, b]) == b)
    }

    @Test func selectionAfterRemovalMovesToTheFirstRemainingRow() {
        let a = UUID(), b = UUID()
        #expect(ReadStateHeaderActions.selection(UUID(), afterRemovalIn: [a, b]) == a)
        #expect(ReadStateHeaderActions.selection(nil, afterRemovalIn: [a, b]) == a)
    }

    @Test func selectionAfterRemovalOfEveryRowIsNil() {
        #expect(ReadStateHeaderActions.selection(UUID(), afterRemovalIn: []) == nil)
        #expect(ReadStateHeaderActions.selection(nil, afterRemovalIn: []) == nil)
    }
}

// MARK: - Source and latest unread (#0704, #0699)

extension BellFeedStoreTests {
    @Test func entrySourceDecodesFromDataWithoutSource() throws {
        for (message, expected) in [(nil, BellSource.bell), ("hi", BellSource.osc)] as [(String?, BellSource)] {
            var entry = makeEntry()
            entry.message = message
            var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
            #expect(object.removeValue(forKey: "source") != nil, "precondition")
            let decoded = try JSONDecoder().decode(BellFeedEntry.self, from: JSONSerialization.data(withJSONObject: object))
            #expect(decoded.source == expected)
        }
    }

    @Test func collapseIgnoresSource() {
        let store = BellFeedStore()
        let tabID = UUID()
        let now = Date()
        let osc = BellFeedEntry(timestamp: now, windowID: UUID(), sessionID: UUID(), paneID: UUID(), tabID: tabID,
                                surfaceID: UUID(), message: "same", source: .osc)
        var cli = osc
        cli.id = UUID()
        cli.timestamp = now.addingTimeInterval(1)
        cli.firstOccurrenceAt = cli.timestamp
        cli.source = .cli
        _ = store.recordOrCollapse(osc)
        _ = store.recordOrCollapse(cli)
        #expect(store.entries.count == 1)
        #expect(store.entries.first?.source == .osc)
        #expect(store.entries.first?.repeatCount == 2)
    }

    @Test func latestUnreadEntryIsNewestUnseen() {
        let store = BellFeedStore()
        let unread = makeEntry(timestamp: Date(timeIntervalSince1970: 100))
        let newerRead = makeEntry(seen: true, timestamp: Date(timeIntervalSince1970: 200))
        store.record(unread)
        store.record(newerRead)
        #expect(store.latestUnreadEntry?.id == unread.id)
    }

    @Test func latestUnreadEntrySkipsSystemEntry() {
        let store = BellFeedStore()
        let unread = makeEntry(timestamp: Date(timeIntervalSince1970: 100))
        let id = BellFeedEntry.systemID
        store.record(unread)
        store.record(BellFeedEntry(timestamp: Date(timeIntervalSince1970: 200), windowID: id, sessionID: id, paneID: id,
                                   tabID: id, surfaceID: id, message: "mem", source: .system))
        #expect(store.latestUnreadEntry?.id == unread.id)
    }

    @Test func latestUnreadEntryIsNilWhenAllSeen() {
        let store = BellFeedStore()
        store.record(makeEntry(seen: true))
        #expect(store.latestUnreadEntry == nil)
    }

    @Test func latestUnreadEntryFollowsCollapsedRepeatToTop() {
        let store = BellFeedStore()
        let tabID = UUID()
        let first = makeEntry(tabID: tabID, timestamp: Date(timeIntervalSince1970: 100))
        let other = makeEntry(timestamp: Date(timeIntervalSince1970: 200))
        _ = store.recordOrCollapse(first)
        _ = store.recordOrCollapse(other)
        var repeatEntry = makeEntry(tabID: tabID, timestamp: Date(timeIntervalSince1970: 300))
        repeatEntry.sessionID = first.sessionID
        repeatEntry.windowID = first.windowID
        repeatEntry.paneID = first.paneID
        _ = store.recordOrCollapse(repeatEntry)
        #expect(store.latestUnreadEntry?.id == first.id)
    }

    // MARK: - Alerts from while Batty was closed (#1008)

    private func ring(_ text: String?, at seconds: TimeInterval, tab: UUID = UUID()) -> BellFeedEntry {
        BellFeedEntry(timestamp: Date(timeIntervalSince1970: seconds), windowID: UUID(), sessionID: UUID(), paneID: UUID(), tabID: tab, surfaceID: UUID(), message: text)
    }

    @Test func anOlderRowGoesBelowNewerOnes() {
        let feed = BellFeedStore()
        for (text, time) in [("b", 20), ("d", 40), ("a", 10), ("c", 30)] { feed.record(ring(text, at: TimeInterval(time)), byTime: true) }
        #expect(feed.entries.map(\.message) == ["d", "c", "b", "a"])
        #expect(feed.latestUnreadEntry?.message == "d")
    }

    /// The Mac's clock was set back: the rows there lie in the future.
    @Test func whatRingsNowGoesOnTopWhateverTheTimes() {
        let feed = BellFeedStore()
        let tab = UUID()
        feed.record(ring("ahead", at: 900, tab: tab))
        feed.record(ring("ahead too", at: 1000))
        feed.recordOrCollapse(ring("now", at: 100))
        #expect(feed.latestUnreadEntry?.message == "now")
        feed.recordOrCollapse(ring("ahead", at: 110, tab: tab))
        #expect(feed.entries.map(\.message) == ["ahead", "now", "ahead too"])
        #expect(feed.entries.first?.timestamp == Date(timeIntervalSince1970: 110))
    }

    @Test func aCollapseNeverMovesTimeBack() {
        let feed = BellFeedStore()
        let tab = UUID()
        feed.record(ring("ask", at: 100, tab: tab))
        feed.record(ring("newer", at: 200))
        guard case .collapsed(let row) = feed.recordOrCollapse(ring("ask", at: 50, tab: tab), byTime: true) else {
            Issue.record("expected one row")
            return
        }
        #expect(row.timestamp == Date(timeIntervalSince1970: 100))
        #expect(row.repeatCount == 2)
        #expect(feed.entries.map(\.message) == ["newer", "ask"])
    }
}
