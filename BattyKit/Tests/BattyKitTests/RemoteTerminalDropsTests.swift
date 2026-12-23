// RemoteTerminalDropsTests.swift

@testable import BattyKit
import Foundation
import Testing

struct RemoteTerminalDropsTests {
    private func drops(_ answers: [(time: TimeInterval, ids: Set<String>?)]) -> RemoteTerminalDrops {
        var drops = RemoteTerminalDrops()
        for answer in answers { drops.note(pin: "aa11", disconnected: answer.ids, at: answer.time) }
        return drops
    }

    @Test func aTerminalWithoutATabCountsAfterThirtySeconds() {
        #expect(drops([(100, ["t1"]), (129, ["t1"])]).sure.isEmpty)
        #expect(drops([(100, ["t1"]), (130, ["t1"])]).sure == ["aa11": ["t1"]])
        #expect(drops([(100, ["t1"]), (115, ["t1", "t2"]), (130, ["t1", "t2"])]).sure == ["aa11": ["t1"]])
    }

    @Test func oneAnswerIsNotEnough() {
        let once = drops([(100, ["t1"])])
        #expect(once.sure.isEmpty)
        #expect(once.askAgain(pin: "aa11", at: 100) == 30)
        #expect(once.askAgain(pin: "aa11", at: 120) == 10)
        #expect(once.askAgain(pin: "aa11", at: 500) == 0, "late, but only another answer makes it sure")
        #expect(drops([(100, ["t1"]), (130, ["t1"])]).askAgain(pin: "aa11", at: 130) == nil)
    }

    @Test func anAnswerWithoutItStartsOver() {
        let again = drops([(100, ["t1"]), (130, ["t1"]), (140, []), (150, ["t1"])])
        #expect(again.sure.isEmpty)
        #expect(again.askAgain(pin: "aa11", at: 150) == 30)
        var reopened = drops([(100, ["t1", "t2"]), (130, ["t1", "t2"])])
        reopened.remove(pin: "aa11", terminalID: "t1")
        #expect(reopened.sure == ["aa11": ["t2"]])
    }

    @Test func aFailedAnswerStartsOver() {
        #expect(drops([(100, ["t1"]), (130, ["t1"]), (140, nil)]).sure.isEmpty)
        #expect(drops([(100, ["t1"]), (120, nil), (135, ["t1"])]).sure.isEmpty)
    }

    /// The caller's clock stands still during sleep, so an answer right
    /// after a long one is only seconds later.
    @Test func timeAsleepDoesNotCount() {
        let woken = drops([(100, ["t1"]), (105, ["t1"])])
        #expect(woken.sure.isEmpty)
        #expect(woken.askAgain(pin: "aa11", at: 105) == 25)
    }

    @Test func eachServerIsJudgedAlone() {
        var drops = drops([(100, ["t1"])])
        drops.note(pin: "bb22", disconnected: ["t1"], at: 120)
        drops.note(pin: "aa11", disconnected: ["t1"], at: 130)
        #expect(drops.sure == ["aa11": ["t1"]])
        #expect(drops.askAgain(pin: "bb22", at: 130) == 20)
        drops.note(pin: "bb22", disconnected: nil, at: 131)
        #expect(drops.sure == ["aa11": ["t1"]])
        drops.keepOnly(pins: ["bb22"])
        #expect(drops.sure.isEmpty)
    }
}
