// UnconfirmedInputTests.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
import Foundation
import HostProtocol
import Testing

/// Which input goes to the helper after a lost connection (#1272).
nonisolated struct UnconfirmedInputTests {
    private func input(_ sent: [String], held: [String] = [], limit: Int = UnconfirmedInput.defaultLimit) -> UnconfirmedInput {
        var input = UnconfirmedInput(limit: limit)
        for text in sent { input.append(Data(text.utf8), isSent: true) }
        for text in held { input.append(Data(text.utf8), isSent: false) }
        return input
    }

    private func frames(_ texts: String...) -> UnconfirmedInput.Resumption {
        .send(texts.map { Data($0.utf8) })
    }

    @Test func confirmingDropsOnlyWhatWasRead() {
        var input = input(["ab", "c", "d"])
        input.confirm(upTo: 3)
        let result = input.resume(received: 3)
        #expect(result == frames("d"))
    }

    @Test(arguments: [(0, ["ls ", "-la", "\r"]), (3, ["-la", "\r"]), (6, ["\r"])] as [(UInt64, [String])])
    func resumingSendsExactlyTheRest(received: UInt64, rest: [String]) {
        var input = input(["ls ", "-la"], held: ["\r"])
        let result = input.resume(received: received)
        #expect(result == .send(rest.map { Data($0.utf8) }))
    }

    /// The positions go on from the helper's count, also when the rest is
    /// lost on the next connection too.
    @Test func aSecondLossGoesOnFromTheFirst() {
        var input = input(["a", "b"])
        let result1 = input.resume(received: 1)
        #expect(result1 == frames("b"))
        input.append(Data("b".utf8), isSent: true)
        input.append(Data("c".utf8), isSent: true)
        let result2 = input.resume(received: 2)
        #expect(result2 == frames("c"))
    }

    @Test func nothingUnconfirmedSendsNothing() {
        for received in [UInt64?.none, 2] {
            var input = input(["ls"])
            input.confirm(upTo: 2)
            let result = input.resume(received: received)
            #expect(result == .send([]))
        }
    }

    @Test func aCountInsideAPasteIsACutPaste() {
        var input = input(["\u{1B}[200~", "rm\r"], held: ["\u{1B}[201~"])
        let result = input.resume(received: 6)
        #expect(result == .lost(midLine: true))
        #expect(!input.hasUnsent)
    }

    @Test func aPasteThatNeverArrivedIsSentWhole() {
        var sent = input(["a", "\u{1B}[200~", "rm\r"], held: ["\u{1B}[201~"])
        let result1 = sent.resume(received: 1)
        #expect(result1 == frames("\u{1B}[200~", "rm\r", "\u{1B}[201~"))
        var held = input([], held: ["\u{1B}[200~", "rm\r", "\u{1B}[201~"])
        let result2 = held.resume(received: nil)
        #expect(result2 == frames("\u{1B}[200~", "rm\r", "\u{1B}[201~"))
    }

    @Test(arguments: [UInt64(1), 5, 100])
    func aCountBetweenFramesIsUnknown(received: UInt64) {
        var input = input(["ab", "cd"], held: ["ef"])
        let result = input.resume(received: received)
        #expect(result == .lost(midLine: true))
    }

    /// The helper forgot a count it had: sending from the start would repeat
    /// what is confirmed.
    @Test func aCountBelowWhatIsConfirmedSendsNothing() {
        var input = input(["ab", "cd"])
        input.confirm(upTo: 2)
        let result = input.resume(received: 0)
        #expect(result == .lost(midLine: true))
    }

    @Test func withoutACountOnlyInputThatNeverLeftIsSent() {
        var held = input(["a"], held: ["b"])
        held.confirm(upTo: 1)
        let result1 = held.resume(received: nil)
        #expect(result1 == frames("b"))
        var untaken = input(["a", "b"])
        untaken.confirm(upTo: 1)
        untaken.takeBack(1)
        let result2 = untaken.resume(received: nil)
        #expect(result2 == frames("b"))
        var doubted = input(["a"], held: ["b"])
        let result3 = doubted.resume(received: nil)
        #expect(result3 == .lost(midLine: true))
    }

    /// `ls` may have arrived without its Return, so a line may be open though
    /// the user ended it.
    @Test func aLineThatMayHaveArrivedInPartCountsAsUnfinished() {
        var whole = input(["make\r"])
        let result1 = whole.resume(received: nil)
        #expect(result1 == .lost(midLine: false))
        var keys = input(["l", "s", "\r"])
        let result2 = keys.resume(received: nil)
        #expect(result2 == .lost(midLine: true))
        var begun = input(["cd ", "x\r"])
        begun.confirm(upTo: 3)
        let result3 = begun.resume(received: nil)
        #expect(result3 == .lost(midLine: true))
    }

    @Test func aReportInDoubtIsNoLoss() {
        var input = input(["ls\r", "\u{1B}[I"], held: ["x"])
        input.confirm(upTo: 3)
        let result = input.resume(received: nil)
        #expect(result == frames("x"))
    }

    /// Another helper process: its count is its own.
    @Test func anotherHelpersCountSaysNothing() {
        var doubted = input(["ls\r"])
        let result1 = doubted.resume(received: 0, isStarting: true, isSameHelper: false)
        #expect(result1 == .lost(midLine: false))
        doubted.append(Data("a".utf8), isSent: true)
        doubted.append(Data("b".utf8), isSent: true)
        let result2 = doubted.resume(received: 1)
        #expect(result2 == frames("b"), "goes on from the new helper's count")
    }

    @Test func aStartingShellGetsNoControlC() {
        var input = input(["rm\r", "\u{03}"], held: ["ls\r"])
        let result1 = input.resume(received: 0, isStarting: true)
        #expect(result1 == frames("ls\r"))
        var pasted = self.input(["\u{1B}[200~", "\u{03}", "\u{1B}[201~"])
        let result2 = pasted.resume(received: 0, isStarting: true)
        #expect(result2 == frames("\u{1B}[200~", "\u{03}", "\u{1B}[201~"))
        var partly = self.input(["make 99\r", "\u{03}"])
        let result3 = partly.resume(received: 8, isStarting: true)
        #expect(result3 == frames("\u{03}"), "that shell runs")
    }

    @Test func whatIsKeptHasALimit() {
        let limit = 1024 * 1024
        var input = input([], limit: limit)
        let chunk = Data(repeating: 0x61, count: HostFrame.maxDataChunk)
        for _ in 0..<64 { input.append(chunk, isSent: true) }
        var fromTheStart = input
        let result1 = fromTheStart.resume(received: 0)
        #expect(result1 == .lost(midLine: true))
        var unknown = input
        let result2 = unknown.resume(received: nil)
        #expect(result2 == .lost(midLine: true))
        guard case .send(let rest) = input.resume(received: UInt64(60 * chunk.count)) else {
            Issue.record("what is still kept can be sent")
            return
        }
        #expect(rest.count == 4)
        var keys = self.input([], limit: 64 * 1024)
        for _ in 0..<5000 { keys.append(Data("a".utf8), isSent: false) }
        let result3 = keys.resume(received: 0)
        #expect(result3 == .lost(midLine: true), "single keys cost more than their byte")
    }

    @Test func aHeartbeatAfterItPutsAForgottenPartRight() {
        var input = input([], limit: 1024)
        for _ in 0..<100 { input.append(Data("a".utf8), isSent: true) }
        input.confirm(upTo: 100)
        let result = input.resume(received: nil)
        #expect(result == .send([]))
    }
}
