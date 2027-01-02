// PromptFeedEntryTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import Foundation
import GatewayProtocol
import Testing

/// Counts how often `entries` is written.
@MainActor
private final class FeedWrites {
    private let feed: BellFeedStore
    private(set) var count = 0

    init(_ feed: BellFeedStore) {
        self.feed = feed
        follow()
    }

    private func follow() {
        withObservationTracking { _ = feed.entries } onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.count += 1
                self?.follow()
            }
        }
    }
}

/// What the Bell Feed can do with the entry of a permission prompt.
@MainActor
struct PromptFeedEntryTests {
    private static let text = "macOS on studio asks for access to the camera."
    private static let ref = PromptRef(pin: "aa11", id: "p-1", serverName: "studio")
    private let time = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(_ prompt: PromptRef? = Self.ref, _ message: String? = Self.text, tab: UUID = UUID(), summary: String? = nil,
                       seen: Bool = false, at offset: TimeInterval = 0) -> BellFeedEntry {
        BellFeedEntry(id: prompt?.entryID ?? UUID(), timestamp: time.addingTimeInterval(offset), windowID: UUID(), sessionID: UUID(), paneID: UUID(),
                      tabID: tab, surfaceID: tab, message: message, summary: summary, seen: seen, source: prompt == nil ? .osc : .remote, prompt: prompt)
    }

    private func serverEntry(_ prompt: PromptRef) -> BellFeedEntry {
        let id = BellFeedEntry.systemID
        return BellFeedEntry(id: prompt.entryID, timestamp: time, windowID: id, sessionID: id, paneID: id, tabID: id, surfaceID: id,
                             message: Self.text, source: .remote, prompt: prompt)
    }

    /// How often `entries` is written while `body` runs.
    private func writes(_ feed: BellFeedStore, during body: () -> Void) -> Int {
        let writes = FeedWrites(feed)
        body()
        return writes.count
    }

    @Test func updateChangesTextAndPlaceInOneWrite() {
        let row = entry(), other = entry(nil, "other"), tab = UUID(), session = UUID()
        let feed = BellFeedStore(entries: [row, other])
        var old: BellFeedEntry?
        let count = writes(feed) {
            old = feed.update(id: row.id) {
                $0.message = "changed"
                $0.sessionID = session
                $0.tabID = tab
            }
        }
        #expect(count == 1)
        #expect(old == row)
        var expected = row
        (expected.message, expected.sessionID, expected.tabID) = ("changed", session, tab)
        #expect(feed.entries.first { $0.id == row.id } == expected)
        #expect(feed.entries.contains(other) && feed.entries.count == 2 && feed.unseenCount == 2)
    }

    @Test func anEqualUpdateDoesNotNotify() {
        let row = entry(), feed = BellFeedStore(entries: [row])
        let count = writes(feed) {
            #expect(feed.update(id: row.id) { $0.message = Self.text } == nil)
            #expect(feed.update(id: UUID()) { $0.message = "changed" } == nil)
        }
        #expect(count == 0)
        #expect(feed.entries == [row])
    }

    @Test func removeLowersTheCountsAndSettles() {
        let row = entry(), read = entry(PromptRef(pin: "aa11", id: "p-2"), seen: true), other = entry(nil, "other")
        let feed = BellFeedStore(entries: [row, read, other])
        var settled: [Set<UUID>] = [], removed: [Set<UUID>] = []
        feed.onEntriesSettled = { settled.append($0) }
        feed.onEntriesRemoved = { removed.append($0) }
        #expect(feed.unseenCount == 2 && feed.readCount == 1, "precondition")
        #expect(Set(feed.remove(ids: [row.id, read.id, UUID()])) == [row, read])
        #expect(feed.entries == [other])
        #expect(feed.unseenCount == 1 && feed.readCount == 0)
        #expect(settled == [[row.id, read.id]] && removed == settled)
    }

    @Test func removeWithoutAMatchDoesNotNotify() {
        let row = entry(), feed = BellFeedStore(entries: [row])
        var calls = 0
        feed.onEntriesSettled = { _ in calls += 1 }
        feed.onEntriesRemoved = { _ in calls += 1 }
        let count = writes(feed) {
            #expect(feed.remove(ids: [UUID()]).isEmpty)
            #expect(feed.remove(ids: []).isEmpty)
        }
        #expect(count == 0 && calls == 0)
        #expect(feed.entries == [row])
    }

    /// A visit and a close both remove by Tab.
    @Test func removingByTabLeavesPrompts() {
        let tab = UUID(), row = entry(tab: tab), bell = entry(nil, "bell", tab: tab), feed = BellFeedStore(entries: [row, bell])
        #expect(feed.rowCounts(matchingTabIDs: [tab]) == (1, 1), "what the CLI says was removed")
        #expect(feed.removeEntries(matchingTabIDs: [tab]) == [bell])
        #expect(feed.entries == [row] && feed.unseenCount == 1)
        var calls = 0
        feed.onEntriesSettled = { _ in calls += 1 }
        feed.onEntriesRemoved = { _ in calls += 1 }
        let count = writes(feed) { #expect(feed.removeEntries(matchingTabIDs: [tab]).isEmpty) }
        #expect(count == 0 && calls == 0)
    }

    @Test func aBellWithTheSameTextDoesNotJoinAPrompt() {
        let tab = UUID(), row = entry(tab: tab), feed = BellFeedStore(entries: [row])
        let bell = entry(nil, tab: tab, at: 1)
        #expect(feed.recordOrCollapse(bell) == .recorded(bell))
        #expect(feed.entries == [bell, row])
        // Nor does a prompt join a bell.
        let second = entry(PromptRef(pin: "aa11", id: "p-2"), tab: tab, at: 2)
        #expect(feed.recordOrCollapse(second) == .recorded(second))
        #expect(feed.entries.allSatisfy { $0.repeatCount == 1 } && feed.entries.count == 3)
    }

    @Test func theTextIsShownAsItIs() {
        let raw = "macOS: macOS on studio … “**x** `y`” " + String(repeating: "n", count: 400)
        #expect(entry(nil, raw).displayText != raw, "precondition")
        #expect(entry(Self.ref, raw).displayText == raw)
        #expect(entry(Self.ref, raw, summary: "short").displayText == raw)
        #expect(entry(Self.ref, "").displayText == nil && entry(Self.ref, nil).displayText == nil)
    }

    @Test func theEntryIDDiffersByServerAndPrompt() {
        func id(_ pin: String?, _ prompt: String) -> UUID { PromptRef(pin: pin, id: prompt).entryID }
        #expect(id("aa11", "p-1") == UUID(uuidString: "DB7C0360-D40D-D808-562F-22A2F84462D6"))
        #expect(PromptRef(pin: "aa11", id: "p-1", serverName: "renamed").entryID == id("aa11", "p-1"))
        #expect(Set([id("aa11", "p-1"), id("bb22", "p-1"), id("aa11", "p-2"), id("aa1", "1p-1"), id(nil, "p-1"), id(nil, "aa11p-1")]).count == 6)
    }

    @Test func aPromptIsNotSavedForARelaunch() throws {
        let store = AppStateStore()
        let window = store.windows[0], session = store.sessions[0]
        let tab = session.tree.allPanes[0].activeTabID
        for var row in [entry(tab: tab), entry(nil, "bell", tab: tab)] {
            (row.windowID, row.sessionID) = (window.id.value, session.id)
            store.bellFeed.record(row)
        }
        let snapshot = HostLayoutSnapshot.capture(windows: store.windows, frame: { _ in nil }, held: nil)
        #expect(HostLayoutSnapshot.Unread.capture(windows: store.windows, held: nil, in: snapshot)?.bells.map(\.message) == ["bell"])
    }

    @Test func olderEntriesDecodeWithoutAPrompt() throws {
        let row = entry()
        let data = try JSONEncoder().encode(row)
        #expect(try JSONDecoder().decode(BellFeedEntry.self, from: data) == row)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object.removeValue(forKey: "prompt") != nil)
        let older = try JSONDecoder().decode(BellFeedEntry.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.prompt == nil && older.id == row.id && older.message == Self.text)
    }

    @Test func bellListNamesTheServer() throws {
        let store = AppStateStore()
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        store.remoteServerDirectory = RemoteServerDirectory(calls: FakeGatewayCalls(), gateOn: { true }, localHostName: "x",
                                                            defaults: testDefaults.defaults, clock: TestClock())
        store.remoteServerDirectory.replace(with: [GatewayPairedServer(
            pin: "aa11", name: "renamed", pairedAt: time, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil)])
        store.bellFeed.record(serverEntry(PromptRef(pin: nil, id: "p-3")))
        store.bellFeed.record(serverEntry(PromptRef(pin: "bb22", id: "p-2", serverName: "joe")))
        store.bellFeed.record(serverEntry(Self.ref))
        let rows = try store.bellListForXPC(BellListRequest(sessionID: nil, unreadOnly: false)).get().entries
        #expect(rows.map(\.path) == ["renamed", "joe", "Batty"])
        #expect(rows.allSatisfy { $0.title == Self.text && $0.source == .remote && $0.sessionID == nil })
    }
}
