// LostLineGuardTests.swift

@testable import BattyPaneModel
import Foundation
import Testing

/// The Return after a lost piece of a line (#1272).
nonisolated struct LostLineGuardTests {
    private func armed() -> LostLineGuard {
        var guardian = LostLineGuard()
        guardian.arm(at: .seconds(100))
        return guardian
    }

    /// Each write, a tenth of a second after the one before; true where it
    /// was kept back.
    private func type(_ writes: [String], into guardian: inout LostLineGuard) -> [Bool] {
        writes.enumerated().map { guardian.holdsBack(Data($1.utf8), at: .seconds(100) + .milliseconds(100 * $0)) }
    }

    private func isUnfinished(after writes: [String]) -> Bool {
        var line = TypedLine()
        for write in writes { line.feed(Data(write.utf8)) }
        return line.isUnfinished
    }

    @Test func theFirstReturnAfterALossIsHeldBackOnce() {
        var guardian = armed()
        let result = type(["./x", "\r", "\r", "ls", "\r"], into: &guardian)
        #expect(result == [false, true, false, false, false])
    }

    @Test func aWriteWithALineEndIsHeldBackWhole() {
        var guardian = armed()
        let result = type(["./x\r", "./x\r"], into: &guardian)
        #expect(result == [true, false])
    }

    @Test func textPassesWhileItIsArmed() {
        var guardian = armed()
        let result = type(["q", "j", "\u{7F}", "\u{1B}[A", "\u{1B}[I", "\u{04}"], into: &guardian)
        #expect(result == Array(repeating: false, count: 6))
        #expect(guardian.isArmed)
    }

    @Test func nothingIsHeldBackWithoutALoss() {
        var guardian = LostLineGuard()
        let result = type(["x", "\r"], into: &guardian)
        #expect(result == [false, false])
    }

    @Test func aPastePassesAndItsReturnDoesNot() {
        var guardian = armed()
        let result = type(["\u{1B}[200~", "a\rb\r", "\u{1B}[201~", "\r"], into: &guardian)
        #expect(result == [false, false, false, true])
    }

    /// Its beginning was kept back or lost.
    @Test func theRestOfAPasteWithoutItsBeginningIsKeptBack() {
        var guardian = armed()
        let result = type(["x\r\u{1B}[200~", "a\rb\r", "ls\r"], into: &guardian)
        #expect(result == [true, true, false])
    }

    @Test func aLostPasteCountsAsAnUnfinishedLine() {
        #expect(isUnfinished(after: ["\u{1B}[200~rm -rf build\r\u{1B}[201~"]))
        #expect(isUnfinished(after: ["\u{1B}[200~", "make\r", "\u{1B}[201~"]))
        #expect(!isUnfinished(after: ["\u{1B}[200~", "make\r", "\u{1B}[201~", "\r"]))
    }

    @Test func aWholeLineLostDoesNotArmIt() {
        #expect(!isUnfinished(after: ["make", "\r"]))
        #expect(!isUnfinished(after: ["make", "\u{03}"]))
        #expect(!isUnfinished(after: ["make", "\u{1B}[99;5u"]))
        #expect(!isUnfinished(after: ["make", "\u{1B}[13u", "\u{1B}[13;1:3u"]), "the key let go is no typing")
        #expect(isUnfinished(after: ["make\r", "rm "]))
    }

    @Test(arguments: ["\u{03}", "\u{1B}[99;5u", "\u{1B}[99;133:1u"])
    func controlCEndsIt(key: String) {
        var guardian = armed()
        let result = type(["x", key, "\r"], into: &guardian)
        #expect(result == [false, false, false])
    }

    @Test(arguments: ["\u{1B}[13u", "\u{1B}[13;1u", "\u{1B}[13;65:1u", "\u{1B}[57414;129u", "\u{1B}OM", "\n"])
    func kittyReturnCounts(key: String) {
        var guardian = armed()
        let result = type(["x", key, key], into: &guardian)
        #expect(result == [false, true, false])
    }

    /// Shift-Return types a new line, and a key let go does nothing.
    @Test(arguments: ["\u{1B}[13;2u", "\u{1B}[13;1:3u", "\u{1B}[127u"])
    func otherKeysAreNoReturn(key: String) {
        var guardian = armed()
        let result = type(["x", key], into: &guardian)
        #expect(result == [false, false])
        #expect(guardian.isArmed)
    }

    @Test func aPauseEndsIt() {
        var guardian = armed()
        let result1 = guardian.holdsBack(Data("x".utf8), at: .seconds(102.9))
        #expect(!result1)
        #expect(guardian.isArmed)
        let result2 = guardian.holdsBack(Data("\r".utf8), at: .seconds(105.9))
        #expect(!result2)
        #expect(!guardian.isArmed)
        var typing = armed()
        let result3 = typing.holdsBack(Data("x".utf8), at: .seconds(102.9))
        #expect(!result3)
        let result4 = typing.holdsBack(Data("\r".utf8), at: .seconds(105.8))
        #expect(result4)
    }

    @Test func reportsDoNotArmIt() {
        #expect(!isUnfinished(after: ["\u{1B}[I", "\u{1B}[1;1R"]))
        var guardian = armed()
        let result1 = guardian.holdsBack(Data("\u{1B}[I".utf8), at: .seconds(102.9))
        #expect(!result1)
        let result2 = guardian.holdsBack(Data("\r".utf8), at: .seconds(103))
        #expect(!result2, "a report isn't typing")
    }
}
