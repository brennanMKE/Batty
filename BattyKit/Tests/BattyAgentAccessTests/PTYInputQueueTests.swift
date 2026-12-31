// PTYInputQueueTests.swift

@testable import BattyHostTestSupport
import Darwin
import Foundation
@testable import BattyKitTestSupport
@testable import HostProtocol
import Testing

nonisolated struct PTYInputQueueTests {
    private static let start = BracketedPasteScanner.start
    private static let end = BracketedPasteScanner.end

    private func text(_ string: String) -> Data { Data(string.utf8) }

    private func paste(_ string: String) -> Data { Self.start + text(string) + Self.end }

    private func offer(_ data: Data, to queue: inout PTYInputQueue, refused: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
        let wasRefused = queue.accept(data)
        #expect(wasRefused == refused, sourceLocation: sourceLocation)
    }

    @Test func keepsEverythingUnderTheLimit() {
        var queue = PTYInputQueue()
        let data = PasteFixture.text(bytes: 3 * 1024 * 1024)
        for chunk in PasteFixture.chunks(Self.start + data + Self.end + text("\u{1B}:wq\r")) {
            offer(chunk, to: &queue, refused: false)
        }
        #expect(queue.waiting == Self.start + data + Self.end + text("\u{1B}:wq\r"))
        queue.consume(2 * 1024 * 1024)
        #expect(queue.waiting == (Self.start + data + Self.end + text("\u{1B}:wq\r")).dropFirst(2 * 1024 * 1024))
    }

    @Test func findsMarkersSplitAcrossWrites() {
        let whole = text("a") + paste("text") + text("b")
        for size in 1...7 {
            var queue = PTYInputQueue()
            var seen: [Bool] = []
            for chunk in PasteFixture.chunks(whole, size: size) {
                _ = queue.accept(chunk)
            }
            while !queue.isEmpty {
                queue.consume(1)
                seen.append(queue.written.isInside)
            }
            #expect(seen == (0..<whole.count).map { (6..<16).contains($0) }, "chunks of \(size)")
        }
    }

    @Test func refusesAWholePasteThatDoesNotFit() {
        for size in [1, 5, 1000] {
            var queue = PTYInputQueue(limit: 40, pasteRoom: 30)
            offer(text("0123456789abc"), to: &queue, refused: false)
            var refusals = 0
            for chunk in PasteFixture.chunks(paste("not this"), size: size) where queue.accept(chunk) { refusals += 1 }
            #expect(refusals == 1, "chunks of \(size)")
            // A marker split over two writes leaves an empty paste at most.
            let expected = size == 1000 ? text("0123456789abc") : text("0123456789abc") + Self.start + Self.end
            #expect(queue.waiting == expected, "chunks of \(size)")
        }
    }

    @Test func anAdmittedPasteIsNeverCut() {
        var queue = PTYInputQueue(limit: 40, pasteRoom: 30)
        let long = String(repeating: "x", count: 500)
        for chunk in PasteFixture.chunks(paste(long), size: 7) { offer(chunk, to: &queue, refused: false) }
        #expect(queue.waiting == paste(long))
    }

    @Test func keysAreTakenWhenFull() {
        var queue = PTYInputQueue(limit: 10, pasteRoom: 5)
        _ = queue.accept(paste("over the limit"))
        offer(text("\u{1B}"), to: &queue, refused: false)
        offer(text(":q\r"), to: &queue, refused: false)
        #expect(queue.waiting == paste("over the limit") + text("\u{1B}:q\r"))
        offer(Data(repeating: 0x61, count: 2000), to: &queue, refused: true)
        #expect(queue.waiting == paste("over the limit") + text("\u{1B}:q\r"))
    }

    /// #1106: the answers to queries of a program that never reads.
    @Test func smallWritesStopAtTheirOwnLimit() {
        var queue = PTYInputQueue(limit: 20, pasteRoom: 20, smallWriteRoom: 10)
        for _ in 0..<100 { offer(text("\u{1B}[1;1R"), to: &queue, refused: false) }
        #expect(queue.count == 30)
        #expect(queue.waiting == text(String(repeating: "\u{1B}[1;1R", count: 5)))
    }

    @Test func smallWritesPastALargeOneHaveRoomOfTheirOwn() {
        var queue = PTYInputQueue(limit: 2000, pasteRoom: 2000, smallWriteRoom: 5)
        offer(Data(repeating: 0x61, count: 2000), to: &queue, refused: false)
        offer(text(":wq\r"), to: &queue, refused: false)
        offer(text("no"), to: &queue, refused: false)
        #expect(queue.waiting.suffix(4) == text(":wq\r"))
        #expect(queue.count == 2004)
    }

    @Test func aDroppedSmallWriteIsNeitherCutNorReported() {
        var queue = PTYInputQueue(limit: 4, pasteRoom: 4, smallWriteRoom: 4)
        offer(text("123456"), to: &queue, refused: false)
        #expect(!queue.isDroppingSmallWrites)
        offer(text("ab\r"), to: &queue, refused: false)
        #expect(queue.waiting == text("123456"))
        #expect(queue.isDroppingSmallWrites)
        offer(text("78"), to: &queue, refused: false)
        #expect(queue.waiting == text("12345678"))
        #expect(!queue.isDroppingSmallWrites)
    }

    @Test func smallWritesAreTakenAgainOnceThereIsRoom() {
        var queue = PTYInputQueue(limit: 4, pasteRoom: 4, smallWriteRoom: 4)
        offer(text("12345678"), to: &queue, refused: false)
        offer(text("\r"), to: &queue, refused: false)
        queue.consume(3)
        offer(text("abc"), to: &queue, refused: false)
        #expect(queue.waiting == text("45678abc"))
        #expect(!queue.isDroppingSmallWrites)
    }

    /// `./x` must not run where `rm -rf ./x` was typed.
    @Test func theRestOfALineThatLostItsBeginningIsDroppedToo() {
        var queue = PTYInputQueue(limit: 30, pasteRoom: 5, smallWriteRoom: 0)
        offer(text(String(repeating: ".", count: 30)), to: &queue, refused: false)
        offer(text("rm -rf "), to: &queue, refused: false)
        queue.consume(30)
        for key in ["./", "x", "\r"] { offer(text(key), to: &queue, refused: false) }
        #expect(queue.isEmpty)
        offer(text("ls\r"), to: &queue, refused: false)
        #expect(queue.waiting == text("ls\r"))
    }

    @Test func aProgramStillGetsItsAnswersWhileALineIsDropped() {
        var queue = PTYInputQueue(limit: 3000, pasteRoom: 5, smallWriteRoom: 0)
        offer(Data(repeating: 0x61, count: 3000), to: &queue, refused: false)
        offer(text("rm -rf "), to: &queue, refused: false)
        queue.consume(3000)
        offer(text("\u{1B}[1;1R"), to: &queue, refused: false)
        #expect(queue.waiting == text("\u{1B}[1;1R"))
        offer(Data(repeating: 0x62, count: 2000), to: &queue, refused: true)
        offer(text("\r"), to: &queue, refused: false)
        #expect(queue.waiting == text("\u{1B}[1;1R"))
        offer(Data(repeating: 0x62, count: 2000), to: &queue, refused: false)
        #expect(queue.count == 2006)
    }

    /// With nothing waiting it isn't a `cancel`.
    @Test func controlCEndsTheDroppingOfALine() {
        var queue = PTYInputQueue(limit: 4, pasteRoom: 4, smallWriteRoom: 0)
        offer(text("1234"), to: &queue, refused: false)
        offer(text("rm "), to: &queue, refused: false)
        queue.consume(4)
        offer(Data([0x03]), to: &queue, refused: false)
        offer(text("ls\r"), to: &queue, refused: false)
        #expect(queue.waiting == Data([0x03]) + text("ls\r"))
    }

    @Test func controlCWorksAtTheLimit() {
        let key = Data([0x03])
        var queue = PTYInputQueue(limit: 4, pasteRoom: 4, smallWriteRoom: 4)
        offer(text("12345678"), to: &queue, refused: false)
        offer(text("x"), to: &queue, refused: false)
        #expect(queue.cancels(key))
        queue.cancel(with: key)
        #expect(queue.waiting == key)
        offer(text("ls\r"), to: &queue, refused: false)
        #expect(queue.waiting == key + text("ls\r"))
    }

    @Test func inputAfterARefusedPasteIsTaken() {
        var queue = PTYInputQueue(limit: 20, pasteRoom: 15)
        _ = queue.accept(text("0123456789"))
        offer(paste("no") + text("yes"), to: &queue, refused: true)
        offer(text("!"), to: &queue, refused: false)
        #expect(queue.waiting == text("0123456789yes!"))
        queue.consume(14)
        offer(paste("ok"), to: &queue, refused: false)
        #expect(queue.waiting == paste("ok"))
    }

    /// A program without bracketed paste gets no markers; the text still
    /// arrives whole or not at all.
    @Test func aLargeTextWithoutMarkersIsDecidedAtItsFirstChunk() {
        let chunk = HostFrame.maxDataChunk
        let data = PasteFixture.text(bytes: 3 * chunk + 200)
        var full = PTYInputQueue(limit: 4 * chunk, pasteRoom: 4 * chunk)
        for piece in PasteFixture.chunks(data) { offer(piece, to: &full, refused: false) }
        #expect(full.waiting == data)
        var refusals = 0
        for piece in PasteFixture.chunks(data) where full.accept(piece) { refusals += 1 }
        #expect(refusals == 1)
        #expect(full.waiting == data)
        offer(text("key"), to: &full, refused: false)
        #expect(full.waiting == data + text("key"))
    }

    @Test func closingEndsAnOpenPasteAndCompletesACutMarker() {
        let cases: [(String, String)] = [
            ("\u{1B}[200~text", "\u{1B}[200~text\u{1B}[201~"),
            ("\u{1B}[200~text\u{1B}[2", "\u{1B}[200~text\u{1B}[201~"),
            ("\u{1B}[200~text\u{1B}[201", "\u{1B}[200~text\u{1B}[201~"),
            ("\u{1B}[200~text\u{1B}[201~", "\u{1B}[200~text\u{1B}[201~"),
            ("\u{1B}[200", "\u{1B}[200~\u{1B}[201~"),
            ("\u{1B}", "\u{1B}"),
            ("ls\r", "ls\r"),
        ]
        for (sent, expected) in cases {
            var queue = PTYInputQueue()
            _ = queue.accept(text(sent))
            queue.closeOpenPaste()
            #expect(queue.waiting == text(expected), "\(sent.debugDescription)")
            queue.closeOpenPaste()
            #expect(queue.waiting == text(expected))
        }
    }

    /// The next client's input must not count as the rest of a refused paste.
    @Test func closingForgetsAPasteThatWasBeingRefused() {
        var queue = PTYInputQueue(limit: 10, pasteRoom: 5)
        _ = queue.accept(text("01234567"))
        offer(Self.start + text("half"), to: &queue, refused: true)
        queue.closeOpenPaste()
        offer(text("ls"), to: &queue, refused: false)
        #expect(queue.waiting == text("01234567ls"))
    }

    @Test func cancelClosesAPasteTheProgramHasSeen() {
        let key = Data([0x03])
        var seen = PTYInputQueue()
        _ = seen.accept(paste("some text") + text("typed"))
        seen.consume(9)
        #expect(seen.cancels(key))
        seen.cancel(with: key)
        #expect(seen.waiting == Self.end + key)

        var unseen = PTYInputQueue()
        _ = unseen.accept(text("a") + paste("some text"))
        unseen.consume(1)
        unseen.cancel(with: key)
        #expect(unseen.waiting == key)

        #expect(!PTYInputQueue().cancels(key), "nothing waits")
        var arriving = PTYInputQueue()
        _ = arriving.accept(Self.start)
        #expect(!arriving.cancels(key), "it is the pasted text")
    }

    @Test func cancelNeverSplitsAMarkerOrACharacter() {
        let key = Data([0x03])
        let start = Self.start
        let sent = start + text("aé日👍b") + Self.end + text("tail")
        for written in 1..<sent.count {
            var queue = PTYInputQueue()
            _ = queue.accept(sent)
            queue.consume(written)
            queue.cancel(with: key)
            let received = sent.prefix(written) + queue.waiting
            #expect(String(data: received, encoding: .utf8) != nil, "after \(written)")
            var scanner = BracketedPasteScanner()
            received.withUnsafeBytes { scanner.feed($0) }
            #expect(scanner == BracketedPasteScanner() || !scanner.isInside && scanner.matched == 0, "after \(written)")
            #expect(received.last == 0x03)
            #expect(queue.waiting.count <= 5 + Self.end.count + 1)
        }
    }

    @Test func recognizesBothFormsOfControlC() {
        for press in ["\u{03}", "\u{1B}[99;5u", "\u{1B}[99;5:1u", "\u{1B}[99;5:2u", "\u{1B}[99;69u", "\u{1B}[99;133:1u", "\u{1B}[99;197:2u"] {
            #expect(PTYInputQueue.isControlC(text(press)))
        }
        for other in ["", "c", "\u{03}\u{03}", "\u{1B}[99;5:3u", "\u{1B}[99;69:3u", "\u{1B}[99;6u", "\u{1B}[99;65u", "\u{1B}[99u", "\u{1B}[100;5u"] {
            #expect(!PTYInputQueue.isControlC(text(other)))
        }
    }

    @Test func carriedOverInputKnowsWhatTheProgramHasSeen() {
        var queue = PTYInputQueue()
        _ = queue.accept(Self.start + text("text"))
        queue.consume(8)
        var next = PTYInputQueue(waiting: queue.waiting, written: queue.written)
        next.closeOpenPaste()
        #expect(next.waiting == text("xt") + Self.end)
        var older = PTYInputQueue(waiting: text("xt"), written: nil)
        older.closeOpenPaste()
        #expect(older.waiting == text("xt"))
    }
}
