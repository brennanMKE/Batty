// BellListPayloadTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

struct BellListPayloadTests {
    private let session = UUID()
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(_ message: String?, seen: Bool = false, at offset: TimeInterval = 0, session: UUID? = nil, source: BellSource? = nil) -> BellFeedEntry {
        BellFeedEntry(timestamp: t0.addingTimeInterval(offset), windowID: UUID(), sessionID: session ?? self.session,
                      paneID: UUID(), tabID: UUID(), surfaceID: UUID(), message: message, seen: seen, source: source)
    }

    private var system: BellFeedEntry {
        let id = BellFeedEntry.systemID
        return BellFeedEntry(timestamp: t0, windowID: id, sessionID: id, paneID: id, tabID: id, surfaceID: id, message: "mem", source: .system)
    }

    private func build(_ feed: [BellFeedEntry], sessionID: UUID? = nil, unreadOnly: Bool = false) -> [BellListEntryPayload] {
        BellListPayloadBuilder.entries(feed, sessionID: sessionID, unreadOnly: unreadOnly, pathLabel: { _ in "p" })
    }

    @Test func listIsNewestFirstLikeTheFeed() {
        let feed = [entry("new", at: 10), entry("old", at: 0)]
        #expect(build(feed).map(\.title) == ["new", "old"])
    }

    @Test func unreadFilterDropsReadRows() {
        let feed = [entry("read", seen: true, at: 10), entry("unread", at: 0)]
        #expect(build(feed, unreadOnly: true).map(\.title) == ["unread"])
    }

    @Test func sessionFilterKeepsOnlyThatSessionAndDropsSystemEntry() {
        let feed = [entry("mine"), entry("theirs", session: UUID()), system]
        #expect(build(feed, sessionID: session).map(\.title) == ["mine"])
    }

    @Test func cliNotifySplitsTitleAndBody() {
        let row = build([entry("Title\nline two\nline three", source: .cli)])[0]
        #expect(row.title == "Title")
        #expect(row.body == "line two\nline three")
        #expect(row.source == .cli)
    }

    @Test func bareBellHasNoTitleOrBody() {
        let row = build([entry(nil)])[0]
        #expect(row.title == nil)
        #expect(row.body == nil)
        #expect(row.source == .bell)
    }

    @Test func systemEntryHasSourceSystemAndNoIDs() throws {
        let row = build([system])[0]
        #expect(row.source == .system)
        #expect(row.windowID == nil && row.sessionID == nil && row.paneID == nil && row.tabID == nil)
        let json = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
        #expect(!json.contains("sessionID"))
    }

    @Test func datesAreISO8601UTC() {
        let row = build([entry("x")])[0]
        #expect(row.time == "2027-01-15T08:00:00Z")
        #expect(row.firstTime == row.time)
    }
}
