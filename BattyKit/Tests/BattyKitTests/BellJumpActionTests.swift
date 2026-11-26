// BellJumpActionTests.swift

import Foundation
import Testing
@testable import BattyKit

/// The dispatch layer shared by the ⌥⌘J shortcut, the Window menu and the palette (#0699).
@MainActor
struct BellJumpActionTests {
    private final class Recorder {
        var beeps = 0
        var closes = 0
        var token: NSObjectProtocol?
    }

    private func observe(_ center: NotificationCenter) -> Recorder {
        let recorder = Recorder()
        recorder.token = center.addObserver(forName: .battyCloseBellFeed, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { recorder.closes += 1 }
        }
        return recorder
    }

    @Test func visitPostsCloseBellFeedAndDoesNotBeep() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        let center = NotificationCenter()
        let r = observe(center)

        let entry = BellJumpAction.run(store: f.store, beep: { r.beeps += 1 }, center: center)

        #expect(entry?.message == "a2")
        #expect(r.closes == 1)
        #expect(r.beeps == 0)
    }

    @Test func nothingUnreadBeepsOncePostsNothingAndWritesNothing() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        _ = f.store.markBellsSeenForXPC(.all)
        f.window.selectedSessionID = f.other.id
        var activations = 0
        f.store.windowActivationObserver = { _ in activations += 1 }
        let rowsBefore = f.store.bellFeed.entries
        let center = NotificationCenter()
        let r = observe(center)

        #expect(BellJumpAction.run(store: f.store, beep: { r.beeps += 1 }, center: center) == nil)

        #expect(r.beeps == 1)
        #expect(r.closes == 0)
        #expect(f.store.bellFeed.entries == rowsBefore)
        #expect(f.window.selectedSessionID == f.other.id)
        #expect(activations == 0)
    }

    @Test func onlySystemEntryUnreadBeeps() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        _ = f.store.markBellsSeenForXPC(.session(f.target.id))
        _ = f.store.markBellsSeenForXPC(.session(f.other.id))
        let center = NotificationCenter()
        let r = observe(center)

        #expect(BellJumpAction.run(store: f.store, beep: { r.beeps += 1 }, center: center) == nil)

        #expect(r.beeps == 1)
        #expect(r.closes == 0)
        #expect(f.store.bellFeed.entries.first { $0.windowID == BellFeedEntry.systemID }?.seen == false)
    }

    @Test func jumpRemovesOnlyTheVisitedTabsRows() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        let visitedRows = f.store.bellFeed.entries.filter { $0.tabID == f.a2 && !$0.seen }.count
        let unseenBefore = f.store.bellFeed.unseenCount
        let center = NotificationCenter()

        BellJumpAction.run(store: f.store, beep: {}, center: center)

        #expect(f.row("a2") == nil)
        #expect(f.row("a1")?.seen == false)
        #expect(f.row("b1")?.seen == false)
        #expect(f.row("o1")?.seen == false)
        #expect(f.store.bellFeed.unseenCount == unseenBefore - visitedRows)
    }
}
