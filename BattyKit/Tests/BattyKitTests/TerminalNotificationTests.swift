// TerminalNotificationTests.swift

@testable import BattyCLICore
import Foundation
import Testing

nonisolated struct TerminalNotificationTests {
    private func text(_ title: String, _ body: String?) throws -> String {
        String(decoding: try #require(TerminalNotification(title: title, body: body)).sequence, as: UTF8.self)
    }

    @Test func sequenceIsOSC777WithTitleAndBody() throws {
        #expect(try text("Tests passed", "12 of 12") == "\u{1B}]777;notify;Tests passed;12 of 12\u{07}")
    }

    @Test(arguments: [nil, "", " \n"])
    func emptyBodyKeepsTheSecondSeparator(body: String?) throws {
        #expect(try text("Done", body) == "\u{1B}]777;notify;Done;\u{07}")
    }

    @Test func semicolonsInTheTitleBecomeCommas() throws {
        #expect(try text("a;b;c", "x") == "\u{1B}]777;notify;a,b,c;x\u{07}")
    }

    @Test func semicolonsInTheBodyStay() throws {
        #expect(try text("t", "a;b") == "\u{1B}]777;notify;t;a;b\u{07}")
    }

    @Test func newlinesAndTabsBecomeOneSpace() throws {
        let notification = try #require(TerminalNotification(title: "\ta\r\nb  c\n", body: "x\n\n\ty\u{2028}z\u{2029}"))
        #expect(notification.title == "a b c")
        #expect(notification.body == "x y z")
        #expect(!notification.isTruncated)
    }

    @Test func controlAndBidiCharactersAreRemoved() throws {
        let removed = "\u{00}\u{07}\u{08}\u{0B}\u{1B}\u{7F}\u{80}\u{9C}\u{9F}\u{061C}\u{200E}\u{200F}\u{202A}\u{202E}\u{2066}\u{2069}"
        let notification = try #require(TerminalNotification(title: "a\(removed)b", body: "c\(removed)d"))
        #expect(notification.title == "ab")
        #expect(notification.body == "cd")
    }

    @Test func aSequenceInTheTextCannotEndOrStartAnother() throws {
        let hostile = "x\u{07}\u{1B}\\\u{9C}\u{1B}]52;c;AAAA\u{07}\u{9D}0;t"
        let bytes = try #require(TerminalNotification(title: hostile, body: hostile)).sequence
        #expect(bytes.filter { $0 == 0x1B }.count == 1)
        #expect(bytes.filter { $0 == 0x07 }.count == 1)
        #expect(bytes.first == 0x1B)
        #expect(bytes.last == 0x07)
        #expect(String(decoding: bytes, as: UTF8.self).unicodeScalars.allSatisfy { !(0x80...0x9F).contains($0.value) })
    }

    @Test func joinedEmojiSurvive() throws {
        let family = "👨‍👩‍👧‍👦"
        #expect(try #require(TerminalNotification(title: family, body: "🏳️‍🌈")).title == family)
    }

    @Test(arguments: [("a", 60, 252), ("語", 20, 84), ("👍", 15, 63), ("👨‍👩‍👧‍👦", 2, 10)])
    func longTextIsCutAtAWholeCharacter(character: String, titleCount: Int, bodyCount: Int) throws {
        let long = String(repeating: character, count: 400)
        let notification = try #require(TerminalNotification(title: long, body: long))
        #expect(notification.title == String(repeating: character, count: titleCount) + "…")
        #expect(notification.body == String(repeating: character, count: bodyCount) + "…")
        #expect(notification.title.utf8.count <= 63)
        #expect(notification.body.utf8.count <= 255)
        #expect(notification.isTruncated)
    }

    @Test func textAtTheLimitIsNotCut() throws {
        let title = String(repeating: "a", count: 63)
        let body = String(repeating: "b", count: 255)
        let notification = try #require(TerminalNotification(title: title, body: body))
        #expect(notification.title == title)
        #expect(notification.body == body)
        #expect(!notification.isTruncated)
        #expect(notification.sequence.count == 333)
        #expect(try #require(TerminalNotification(title: "t", body: body + "b")).isTruncated)
    }

    @Test(arguments: ["", " \n\t", "\u{1B}\u{07}\u{202E}"])
    func titleOfOnlyControlsIsEmpty(title: String) {
        #expect(TerminalNotification(title: title, body: "x") == nil)
    }

    @Test func tmuxWrappingDoublesEscapes() {
        let wrapped = TerminalNotification.tmuxPassthrough(Data("\u{1B}]777;notify;t;b\u{07}".utf8))
        #expect(String(decoding: wrapped, as: UTF8.self) == "\u{1B}Ptmux;\u{1B}\u{1B}]777;notify;t;b\u{07}\u{1B}\\")
    }
}
