// ReplayBoundaryTests.swift

import Foundation
import HostProtocol
import Testing

nonisolated struct ReplayBoundaryTests {
    static let st = Data([0x1B, 0x5C])

    static func data(_ text: String) -> Data { Data(text.utf8) }

    @Test func cutInsideApcWithNoNewlineForOver64KiBSkipsToTheTerminator() {
        let tail = Data(repeating: UInt8(ascii: "Q"), count: 100 * 1024)
        let replay = tail + Self.st + Self.data("\u{1B}_Gm=0;QUJD\u{1B}\\prompt$ ")
        #expect(ReplayBoundary.dropCount(replay, newlineFallback: true) == tail.count + 2)
        #expect(ReplayBoundary.dropCount(replay, newlineFallback: false) == tail.count + 2)
        #expect(ReplayBoundary.trimmed(replay, newlineFallback: false) == Self.data("\u{1B}_Gm=0;QUJD\u{1B}\\prompt$ "))
    }

    @Test func cutInsideOscSkipsToBel() {
        let replay = Self.data("ize=12;inline=1:QUJDREVG\u{07}prompt$ ")
        #expect(ReplayBoundary.trimmed(replay, newlineFallback: false) == Self.data("prompt$ "))
    }

    @Test func cutInsideOscSkipsToEscBackslash() {
        let replay = Self.data("ize=12;inline=1:QUJDREVG\u{1B}\\prompt$ ")
        #expect(ReplayBoundary.trimmed(replay, newlineFallback: false) == Self.data("prompt$ "))
    }

    /// E2 9C 9C: 0x9C as a UTF-8 continuation byte, never an 8-bit ST.
    @Test func byte0x9CIsNotATerminator() {
        let replay = Self.data("\u{271C} mark\nnext")
        #expect(replay.contains(0x9C))
        #expect(ReplayBoundary.dropCount(replay, newlineFallback: false) == 0)
    }

    @Test func lineStartIsNotCutWithoutNewlineFallback() {
        let replay = Self.data("ls -la\r\ntotal 0\r\n")
        #expect(ReplayBoundary.dropCount(replay, newlineFallback: false) == 0)
        #expect(ReplayBoundary.dropCount(replay, newlineFallback: true) == 8)
    }

    @Test func sequenceStartIsNotCut() {
        let replay = Self.data("\u{1B}[0m hello\u{07}\n")
        #expect(ReplayBoundary.dropCount(replay, newlineFallback: false) == 0)
    }

    @Test func newlineBeforeTheTerminatorIsNotAPayload() {
        let replay = Self.data("plain\ntext\u{1B}\\more")
        #expect(ReplayBoundary.dropCount(replay, newlineFallback: false) == 0)
    }

    /// An empty replay shows nothing; the tail alone would show as text.
    @Test func nothingLeftDropsEverything() {
        let replay = Self.data("abc\u{1B}\\")
        #expect(ReplayBoundary.dropCount(replay, newlineFallback: false) == replay.count)
        #expect(ReplayBoundary.trimmed(replay, newlineFallback: false).isEmpty)
    }

    @Test func sliceIndicesAreRelative() {
        let whole = Self.data("xxxxQUJD\u{07}ok")
        let slice = whole.dropFirst(4)
        #expect(ReplayBoundary.dropCount(slice, newlineFallback: false) == 5)
        #expect(ReplayBoundary.trimmed(slice, newlineFallback: false) == Self.data("ok"))
    }
}
