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
}
