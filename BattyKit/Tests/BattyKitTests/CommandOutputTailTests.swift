// CommandOutputTailTests.swift

import Foundation
import Testing
@testable import BattyKit

nonisolated struct CommandOutputTailTests {
    private func lines(_ text: String, tail: Int = 100, maxBytes: Int = 1 << 20, strip: Bool = false) -> (lines: [String], truncated: Bool) {
        CommandOutputTail.lines(from: text, tail: tail, maxBytes: maxBytes, stripHeldFooter: strip)
    }

    @Test func lastLinesReturnsTheRequestedCount() {
        let result = lines("a\nb\nc\nd", tail: 2)
        #expect(result.lines == ["c", "d"])
        #expect(result.truncated == false)
    }

    @Test func fewerLinesThanRequestedReturnsAll() {
        #expect(lines("a\nb", tail: 10).lines == ["a", "b"])
    }

    @Test func trailingBlankLinesAreDroppedBeforeCounting() {
        #expect(lines("a\nb\nc\n\n  \n\n", tail: 2).lines == ["b", "c"])
    }

    @Test func emptyScreenReturnsNoLines() {
        #expect(lines("").lines.isEmpty)
        #expect(lines("\n\n \n").lines.isEmpty)
    }

    @Test func crlfIsNormalised() {
        #expect(lines("a\r\nb\r\n").lines == ["a", "b"])
    }

    @Test func heldScreenFooterIsStrippedOnlyWhenAsked() {
        let text = "out\n\n\(HeldScreenFooter.text)\n\n"
        #expect(lines(text, strip: true).lines == ["out"])
        #expect(lines(text, strip: false).lines == ["out", "", HeldScreenFooter.text])
    }

    @Test func notifyExitLineIsKept() {
        #expect(lines("out\nmake exited 2\n\(HeldScreenFooter.text)", strip: true).lines == ["out", "make exited 2"])
    }

    @Test func byteCapDropsTheOldestLinesAndMarksTruncated() {
        let result = lines("aaaa\nbbbb\ncccc", maxBytes: 9)
        #expect(result.lines == ["bbbb", "cccc"])
        #expect(result.truncated)
    }

    @Test func anOverlongLastLineKeepsItsTail() {
        let result = lines("first\n" + String(repeating: "x", count: 10) + "é末", maxBytes: 6)
        #expect(result.lines == ["xé末"])
        #expect(result.lines[0].utf8.count <= 6)
        #expect(result.truncated)
    }

    @Test func startRowWithoutAScrollbarIsZero() {
        #expect(CommandOutputTail.startRow(total: nil, length: nil, tail: 100) == 0)
    }

    @Test func startRowLeavesAWindowAboveTheTotal() {
        #expect(CommandOutputTail.startRow(total: 10_000, length: 40, tail: 100) == 10_000 - 440)
    }

    @Test func startRowOnASmallScreenIsZero() {
        #expect(CommandOutputTail.startRow(total: 300, length: 40, tail: 100) == 0)
    }
}
