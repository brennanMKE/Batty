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

    /// Every cut of a sequence between plain text counts back to its start.
    @Test(arguments: [
        "\u{1B}[38;5;196m", "\u{1B}[?2004h", "\u{1B}[ q", "\u{1B}]0;title é 漢\u{07}", "\u{1B}]8;;url\u{1B}\\", "\u{1B}P0;1q#0\u{1C}~~é\u{271C}\u{1B}\\",
        "\u{1B}_Gm=0;QUJD\u{1B}\\", "\u{1B}^private\u{1B}\\", "\u{1B}Xstring\u{1B}\\", "\u{1B}(B", "\u{1B}=", "\u{1B}c", "é", "漢", "👩",
    ])
    func unfinishedCountReachesBackToTheStart(_ sequence: String) {
        let bytes = Self.data(sequence)
        for before in ["", "text é", "\u{1B}[31mred", "\u{1B}]0;t\u{07}"].map(Self.data) {
            #expect(ReplayBoundary.unfinishedCount(before) == 0)
            for cut in 1 ..< bytes.count {
                #expect(ReplayBoundary.unfinishedCount(before + bytes.prefix(cut)) == cut, "cut \(cut)")
            }
            #expect(ReplayBoundary.unfinishedCount(before + bytes) == 0)
            #expect(ReplayBoundary.unfinishedCount(before + bytes + Self.data("x")) == 0)
        }
    }

    /// A sequence that CAN or another one cut short is over, and bytes that
    /// can't become a character don't wait for more.
    @Test func unfinishedCountIgnoresWhatWasAborted() {
        #expect(ReplayBoundary.unfinishedCount(Self.data("\u{1B}]0;ti\u{18}text")) == 0)
        #expect(ReplayBoundary.unfinishedCount(Self.data("\u{1B}]0;ti\u{1B}[3")) == 3)
        #expect(ReplayBoundary.unfinishedCount(Data([0x61, 0xE0, 0x80])) == 0)
        #expect(ReplayBoundary.unfinishedCount(Data([0x61, 0xED, 0xA0])) == 0)
        #expect(ReplayBoundary.unfinishedCount(Data([0x80, 0x80, 0x80])) == 0)
        #expect(ReplayBoundary.unfinishedCount(Data([0x61, 0xC3, 0xA9, 0xC3])) == 1)
        #expect(ReplayBoundary.unfinishedCount(Data([0x61, 0xFF])) == 0)
    }

    @Test func highBytesArePayloadInADcsThatIsIgnored() {
        #expect(ReplayBoundary.unfinishedCount(Data([0x61, 0x1B, 0x50, 0x31, 0x3C, 0x9B, 0x6D, 0x62])) == 7)
        #expect(ReplayBoundary.unfinishedCount(Data([0x61, 0x1B, 0x50, 0x31, 0x9B, 0x6D, 0x62])) == 0)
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
