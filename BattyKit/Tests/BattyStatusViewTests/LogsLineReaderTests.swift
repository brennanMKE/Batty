// LogsLineReaderTests.swift

import Foundation
import Testing
@testable import BattyKit

nonisolated struct LogsLineReaderTests {
    @Test func parsesALogEventIntoAnEntry() throws {
        var reader = LogsLineReader()
        let output = reader.read(LogsFixtures.data([LogsFixtures.line(message: "connected", subsystem: "com.example.app", category: "net", pid: 42)]))
        let entry = try #require(output.entries.first)
        #expect(output.entries.count == 1)
        #expect(entry.level == "info")
        #expect(entry.subsystem == "com.example.app")
        #expect(entry.category == "net")
        #expect(entry.process == "example")
        #expect(entry.pid == 42)
        #expect(entry.message == "connected")
        #expect(!entry.messageTruncated)
        #expect(abs(entry.time.timeIntervalSince1970 - 1_796_892_880.695033) < 0.000_01)
    }

    @Test func parsesARealLaunchdLine() throws {
        var reader = LogsLineReader()
        let entry = try #require(reader.read(LogsFixtures.data([LogsFixtures.launchdLine])).entries.first)
        #expect(entry.process == "launchd")
        #expect(entry.pid == 1)
        #expect(entry.level == "default")
        #expect(entry.message == "Remove subscription with token 318402")
    }

    @Test func reportsTheBannerAsTheFirstLineButNoEntry() {
        var reader = LogsLineReader()
        let output = reader.read(LogsFixtures.data([LogsFixtures.banner]))
        #expect(output.sawLine)
        #expect(output.entries.isEmpty)
        #expect(output.dropped == 0)
    }

    @Test func skipsAMalformedLine() {
        var reader = LogsLineReader()
        let output = reader.read(LogsFixtures.data([#"{"eventType":"logEvent","#, LogsFixtures.line(message: "ok")]))
        #expect(output.entries.map(\.message) == ["ok"])
        #expect(output.dropped == 0)
    }

    @Test func skipsNonLogEventTypes() {
        var reader = LogsLineReader()
        let output = reader.read(LogsFixtures.data([
            LogsFixtures.line(message: "a", eventType: "activityCreateEvent"),
            LogsFixtures.line(message: "b", eventType: "signpostEvent"),
            #"{"count":1,"finished":1}"#,
        ]))
        #expect(output.entries.isEmpty)
        #expect(output.sawLine)
    }

    @Test func capsAnOverlongMessageAt8KiBAndMarksItTruncated() throws {
        var reader = LogsLineReader()
        let entry = try #require(reader.read(LogsFixtures.data([LogsFixtures.line(message: String(repeating: "x", count: 10_000))])).entries.first)
        #expect(entry.message.utf8.count == 8_192)
        #expect(entry.messageTruncated)
    }

    @Test func joinsALineSplitAcrossReads() {
        var reader = LogsLineReader()
        let whole = LogsFixtures.data([LogsFixtures.line(message: "split")])
        let first = reader.read(whole.prefix(30))
        #expect(first.entries.isEmpty)
        #expect(!first.sawLine)
        let second = reader.read(whole.dropFirst(30))
        #expect(second.entries.map(\.message) == ["split"])
        #expect(second.sawLine)
    }

    @Test func dropsAndCountsALineOverTheMaximumLength() {
        var reader = LogsLineReader(maxLineBytes: 100)
        let long = Data(String(repeating: "z", count: 80).utf8)
        #expect(reader.read(long).dropped == 0)
        let output = reader.read(long + Data("\n".utf8) + LogsFixtures.data([String(repeating: "y", count: 150), "{}"]))
        #expect(output.dropped == 2)
        let next = reader.read(Data(String(repeating: "w", count: 60).utf8) + Data(String(repeating: "w", count: 60).utf8) + Data("\n".utf8))
        #expect(next.dropped == 1)
        var fresh = LogsLineReader(maxLineBytes: 1_000)
        #expect(fresh.read(LogsFixtures.data([LogsFixtures.line(message: "after")])).entries.count == 1)
    }

    @Test func discardsAnOverlongLineSpanningManyReadsAsOneDrop() {
        var reader = LogsLineReader(maxLineBytes: 100)
        let chunk = Data(String(repeating: "q", count: 90).utf8)
        #expect(reader.read(chunk).dropped == 0)
        #expect(reader.read(chunk).dropped == 0)
        #expect(reader.read(chunk).dropped == 0)
        let output = reader.read(Data("tail\n".utf8))
        #expect(output.dropped == 1)
    }

    @Test func emptySubsystemAndCategoryAreAbsent() throws {
        var reader = LogsLineReader()
        let entry = try #require(reader.read(LogsFixtures.data([LogsFixtures.line(subsystem: "", category: "")])).entries.first)
        #expect(entry.subsystem == nil)
        #expect(entry.category == nil)
    }
}

nonisolated struct LogsBatcherTests {
    @Test func keepsTheNewestPastCapacityAndCountsTheRest() {
        let batcher = LogsBatcher(capacity: 3)
        batcher.append((1...5).map { LogsFixtures.entry("\($0)") }, dropped: 2)
        let (entries, dropped) = batcher.drain()
        #expect(entries.map(\.message) == ["3", "4", "5"])
        #expect(dropped == 4)
    }

    @Test func drainEmptiesAndResetsTheDroppedCount() {
        let batcher = LogsBatcher(capacity: 1)
        batcher.append([LogsFixtures.entry("a"), LogsFixtures.entry("b")])
        _ = batcher.drain()
        let (entries, dropped) = batcher.drain()
        #expect(entries.isEmpty)
        #expect(dropped == 0)
    }
}

nonisolated struct LogsRingTests {
    @Test func keepsTheNewest5000() {
        var ring = LogsRing()
        ring.append((0..<6_000).map { LogsFixtures.entry("\($0)") }, dropped: 0)
        #expect(ring.rows.count == 5_000)
        guard case .record(let first) = ring.rows.first?.kind, case .record(let last) = ring.rows.last?.kind else {
            Issue.record("expected records")
            return
        }
        #expect(first.message == "1000")
        #expect(last.message == "5999")
    }

    @Test func insertsASkippedMarkerBeforeABatchWithDrops() {
        var ring = LogsRing()
        ring.append([LogsFixtures.entry("a")], dropped: 7)
        #expect(ring.rows.map(\.kind) == [.skipped(7), .record(LogsFixtures.entry("a"))])
    }

    @Test func noMarkerWhenNothingWasDropped() {
        var ring = LogsRing()
        ring.append([LogsFixtures.entry("a")], dropped: 0)
        #expect(ring.rows.map(\.kind) == [.record(LogsFixtures.entry("a"))])
    }

    @Test func idsIncreaseAcrossTrims() {
        var ring = LogsRing(capacity: 3)
        ring.append((0..<3).map { LogsFixtures.entry("\($0)") }, dropped: 0)
        ring.append((3..<5).map { LogsFixtures.entry("\($0)") }, dropped: 1)
        #expect(ring.rows.count == 3)
        #expect(ring.rows.map(\.id) == [3, 4, 5])
        #expect(ring.rows.first?.kind == .skipped(1))
    }

    @Test func gapMarkerIsAppended() {
        var ring = LogsRing()
        ring.append([LogsFixtures.entry("a")], dropped: 0)
        ring.appendGap()
        #expect(ring.rows.last?.kind == .gap)
        #expect(ring.rows.last?.id == 1)
    }

    // MARK: History

    private static let t0: TimeInterval = 1_850_000_000

    private static func at(_ seconds: TimeInterval, _ message: String? = nil) -> LogsEntry {
        LogsEntry(time: Date(timeIntervalSince1970: t0 + seconds), level: "info", process: "example", pid: 1,
                  message: message ?? "m\(seconds)")
    }

    private static func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: t0 + seconds)
    }

    private static func messages(_ ring: LogsRing) -> [String] {
        ring.rows.map { row in
            switch row.kind {
            case .record(let entry): entry.message
            case .gap: "gap"
            case .disconnected: "disconnected"
            case .skipped(let count): "skipped \(count)"
            }
        }
    }

    @Test func topWindowEndsAtTheOldestRecordAndReachesBackFifteenMinutes() throws {
        var ring = LogsRing()
        ring.append([Self.at(1_000), Self.at(1_005)], dropped: 3)
        let window = try #require(ring.historyWindow(for: .top, now: Self.date(2_000), topReach: nil))
        #expect(window.until == Self.date(1_000))
        #expect(window.since == Self.date(1_000 - 900))
    }

    @Test func topWindowOnAnEmptyRingEndsNow() throws {
        let ring = LogsRing()
        let window = try #require(ring.historyWindow(for: .top, now: Self.date(2_000), topReach: nil))
        #expect(window.until == Self.date(2_000))
        #expect(window.since == Self.date(1_100))
    }

    @Test func topWindowContinuesFromTheReach() throws {
        var ring = LogsRing()
        ring.append([Self.at(1_000)], dropped: 0)
        let window = try #require(ring.historyWindow(for: .top, now: Self.date(2_000), topReach: Self.date(100)))
        #expect(window.until == Self.date(100))
        #expect(window.since == Self.date(-800))
    }

    @Test func markerWindowSpansTheRecordsAroundIt() throws {
        var ring = LogsRing()
        ring.append([Self.at(10)], dropped: 0)
        ring.appendGap()
        ring.append([Self.at(50)], dropped: 0)
        let window = try #require(ring.historyWindow(for: .marker(id: 1), now: Self.date(2_000), topReach: nil))
        #expect(window.since == Self.date(10))
        #expect(window.until == Self.date(50))
    }

    @Test func markerWindowWithNothingBelowEndsNow() throws {
        var ring = LogsRing()
        ring.append([Self.at(10)], dropped: 0)
        ring.appendDisconnected()
        let window = try #require(ring.historyWindow(for: .marker(id: 1), now: Self.date(2_000), topReach: nil))
        #expect(window.since == Self.date(10))
        #expect(window.until == Self.date(2_000))
    }

    @Test func windowForAGoneMarkerIsNil() {
        var ring = LogsRing()
        ring.append([Self.at(10)], dropped: 0)
        #expect(ring.historyWindow(for: .marker(id: 42), now: Self.date(2_000), topReach: nil) == nil)
    }

    @Test func historyAtTheTopKeepsOnlyRecordsBeforeTheOldestRowInOrder() {
        var ring = LogsRing()
        ring.append([Self.at(100, "live")], dropped: 0)
        let merge = ring.insertHistory([Self.at(10, "a"), Self.at(20, "b"), Self.at(100, "at-until"), Self.at(150, "after")],
                                       anchor: .top, since: Self.date(0), until: Self.date(100), olderLeftOut: 0)
        #expect(Self.messages(ring) == ["a", "b", "live"])
        #expect(merge.inserted == 2)
        #expect(merge.leftOut == 0)
    }

    @Test func historyDropsRecordsAlreadyInTheRingByKey() {
        var ring = LogsRing()
        ring.append([Self.at(50, "same"), Self.at(60, "live")], dropped: 0)
        ring.appendGap()
        ring.append([Self.at(90, "later")], dropped: 0)
        let merge = ring.insertHistory([Self.at(60, "live"), Self.at(60, "different"), Self.at(70, "new")],
                                       anchor: .marker(id: 2), since: Self.date(60), until: Self.date(90), olderLeftOut: 0)
        #expect(Self.messages(ring) == ["same", "live", "different", "new", "later"])
        #expect(merge.inserted == 2)
    }

    @Test func historyOutsideTheWindowIsDropped() {
        var ring = LogsRing()
        ring.append([Self.at(100, "live")], dropped: 0)
        let merge = ring.insertHistory([Self.at(5, "early"), Self.at(15, "in"), Self.at(100, "edge")],
                                       anchor: .top, since: Self.date(10), until: Self.date(100), olderLeftOut: 0)
        #expect(Self.messages(ring) == ["in", "live"])
        #expect(merge.inserted == 1)
    }

    @Test func historyAtTheTopIsLimitedToTheRoomAndCountsTheRest() {
        var ring = LogsRing(capacity: 4)
        ring.append([Self.at(100, "live")], dropped: 0)
        let merge = ring.insertHistory((0..<5).map { Self.at(Double($0), "h\($0)") }, anchor: .top,
                                       since: Self.date(0), until: Self.date(100), olderLeftOut: 2)
        #expect(Self.messages(ring) == ["h2", "h3", "h4", "live"])
        #expect(merge.inserted == 3)
        #expect(merge.leftOut == 4)
    }

    @Test func historyAtTheTopOfAFullRingInsertsNothing() {
        var ring = LogsRing(capacity: 2)
        ring.append([Self.at(100), Self.at(101)], dropped: 0)
        #expect(ring.isFull)
        let merge = ring.insertHistory([Self.at(1, "old")], anchor: .top, since: Self.date(0), until: Self.date(100),
                                       olderLeftOut: 0)
        #expect(merge.inserted == 0)
        #expect(merge.leftOut == 1)
        #expect(ring.rows.count == 2)
    }

    @Test func historyIntoAMarkerGoesRightAfterItAndRemovesItWhenComplete() {
        var ring = LogsRing()
        ring.append([Self.at(10, "before")], dropped: 0)
        ring.appendGap()
        ring.append([Self.at(50, "after")], dropped: 0)
        let merge = ring.insertHistory([Self.at(20, "x"), Self.at(30, "y")], anchor: .marker(id: 1),
                                       since: Self.date(10), until: Self.date(50), olderLeftOut: 0)
        #expect(Self.messages(ring) == ["before", "x", "y", "after"])
        #expect(merge.markerFilled)
        #expect(merge.inserted == 2)
    }

    @Test func historyIntoAMarkerKeepsItWhenOlderRecordsWereLeftOut() {
        var ring = LogsRing()
        ring.append([Self.at(10, "before")], dropped: 0)
        ring.appendGap()
        ring.append([Self.at(50, "after")], dropped: 0)
        let merge = ring.insertHistory([Self.at(40, "y")], anchor: .marker(id: 1),
                                       since: Self.date(10), until: Self.date(50), olderLeftOut: 5)
        #expect(Self.messages(ring) == ["before", "gap", "y", "after"])
        #expect(!merge.markerFilled)
    }

    @Test func historyIntoAMarkerKeepsItWhenTheWindowWasNarrowed() {
        var ring = LogsRing()
        ring.append([Self.at(10, "before")], dropped: 0)
        ring.appendGap()
        ring.append([Self.at(50, "after")], dropped: 0)
        let merge = ring.insertHistory([Self.at(40, "y")], anchor: .marker(id: 1),
                                       since: Self.date(30), until: Self.date(50), olderLeftOut: 0, reachedStart: false)
        #expect(Self.messages(ring) == ["before", "gap", "y", "after"])
        #expect(!merge.markerFilled)
    }

    @Test func historyIntoATrimmedMarkerReportsAnchorGone() {
        var ring = LogsRing(capacity: 2)
        ring.appendGap()
        ring.append([Self.at(10), Self.at(11)], dropped: 0)
        let before = ring.rows
        let merge = ring.insertHistory([Self.at(5)], anchor: .marker(id: 0), since: Self.date(0), until: Self.date(10),
                                       olderLeftOut: 0)
        #expect(merge.anchorGone)
        #expect(ring.rows == before)
    }

    @Test func insertedRowsGetFreshUniqueIDs() {
        var ring = LogsRing()
        ring.append([Self.at(100), Self.at(101)], dropped: 0)
        let merge = ring.insertHistory([Self.at(1), Self.at(2)], anchor: .top, since: Self.date(0), until: Self.date(100),
                                       olderLeftOut: 0)
        #expect(ring.rows.map(\.id) == [2, 3, 0, 1])
        #expect(merge.firstInsertedID == 2)
        #expect(Set(ring.rows.map(\.id)).count == ring.rows.count)
    }

    @Test func markerInsertTrimsTheOldestRowsPastCapacity() {
        var ring = LogsRing(capacity: 4)
        ring.append([Self.at(10, "a"), Self.at(11, "b")], dropped: 0)
        ring.appendGap()
        ring.append([Self.at(50, "c")], dropped: 0)
        _ = ring.insertHistory([Self.at(20, "x"), Self.at(30, "y")], anchor: .marker(id: 2),
                               since: Self.date(11), until: Self.date(50), olderLeftOut: 0)
        #expect(Self.messages(ring) == ["b", "x", "y", "c"])
    }
}
