// GitDiffLinesTests.swift

import Foundation
import Testing
@testable import BattyKit

nonisolated struct GitDiffLinesTests {
    @Test func windowsLineEndsAreLines() {
        let lines = GitDiffLines("@@ -1,2 +1,2 @@\n-one\r\n+two\r\n three\r\n")
        #expect(lines.shown == ["@@ -1,2 +1,2 @@", "-one", "+two", " three"])
        #expect(lines.count == 4)
    }

    @Test func theCarriageReturnIsDropped() {
        #expect(GitDiffLines("+\r\n+a\r\r\n+b\r").shown.map { Array($0.utf8) } == [Array("+".utf8), Array("+a\r".utf8), Array("+b".utf8)])
    }

    @Test func aLoneCarriageReturnStays() {
        #expect(GitDiffLines("+a\rb\n+c").shown == ["+a\rb", "+c"])
    }

    @Test func mixedLineEndsAreLines() {
        #expect(GitDiffLines("-a\n+a\r\n\n é🎉\r\n+d").shown == ["-a", "+a", "", " é🎉", "+d"])
    }

    @Test func aLastLineWithoutAnEndCounts() {
        #expect(GitDiffLines("+a\r\n+b").count == 2)
        #expect(GitDiffLines("+a").shown == ["+a"])
        #expect(GitDiffLines("+a\n\\ No newline at end of file\n").shown == ["+a", "\\ No newline at end of file"])
    }

    @Test func anEmptyDiffHasNoLines() {
        #expect(GitDiffLines("").shown.isEmpty)
        #expect(GitDiffLines("").count == 0)
        #expect(GitDiffLines("\n").shown == [""])
    }

    @Test(arguments: ["\n", "\r\n"])
    func aDiffOfExactlyTheLimitIsNotCut(lineEnd: String) {
        let lines = GitDiffLines(String(repeating: "+a" + lineEnd, count: 2_000))
        #expect(lines.shown.count == 2_000)
        #expect(lines.count == 2_000)
        #expect(GitDiffLines(String(repeating: "+a" + lineEnd, count: 2_001)).count == 2_001)
    }

    @Test func aHugeSingleLineStaysOneLine() {
        let line = "+" + String(repeating: "é", count: 200_000)
        #expect(GitDiffLines(line + "\r\n").shown == [line])
    }

    @Test func theLimitHoldsWithWindowsLineEnds() {
        let lines = GitDiffLines((1...3_000).map { "+\($0)" }.joined(separator: "\r\n"))
        #expect(lines.shown.count == 2_000)
        #expect(lines.shown.last == "+2000")
        #expect(lines.count == 3_000)
    }
}
