// AlertFloodTests.swift

@testable import BattyPaneModel
@testable import BattyHostTestSupport
import Foundation
import HostProtocol
import Testing

/// Batty's own limit for notifications found in a Tab's output (#1174).
nonisolated struct AlertFloodTests {
    private final class Rig {
        let clock = TestClock()
        let announced = AsyncMailbox<Void>()
        let relay: TerminalAlertRelay

        init() {
            let announced = announced
            relay = TerminalAlertRelay(clock: clock) { announced.put(()) }
        }

        func send(_ texts: String...) { relay.add(texts.map(AlertFloodTests.note)) }

        /// The texts of the hand-over that is announced next.
        func next() async -> [String] {
            _ = await announced.next()
            return texts()
        }

        func texts() -> [String] {
            relay.take().map { if case .notification(_, let body) = $0 { body } else { "bell" } }
        }
    }

    private static func note(_ text: String) -> TerminalAlert { .notification(title: "", body: text) }

    @Test func theSecondGoesThroughAtOnceToo() {
        let rig = Rig()
        rig.send("Done", "needs your permission")
        #expect(rig.announced.buffered.count == 1)
        #expect(rig.texts() == ["Done", "needs your permission"])
        #expect(rig.clock.pendingCount == 0)
    }

    @Test func theSameTextWithinFiveSecondsCountsOnce() async {
        let rig = Rig()
        rig.send("a", "a")
        #expect(rig.texts() == ["a"])
        await rig.clock.advance(by: .milliseconds(4900))
        rig.send("a")
        #expect(rig.texts().isEmpty)
        await rig.clock.advance(by: .milliseconds(100))
        rig.send("a")
        #expect(rig.texts() == ["a"])
    }

    /// The other one in between was news, and so is this.
    @Test func aTextThatComesBackAfterAnotherCounts() {
        let rig = Rig()
        rig.send("waiting", "Done", "waiting")
        #expect(rig.texts() == ["waiting", "Done", "waiting"])
    }

    @Test func theLastOfABurstAlwaysArrives() async throws {
        let rig = Rig()
        for number in 1...50 { rig.send("n \(number)") }
        #expect(await rig.next() == ["n 1", "n 2", "n 3", "n 4", "n 5"])
        #expect(rig.announced.buffered.isEmpty)
        try #require(await rig.clock.waitForSleepers(1))
        #expect(rig.clock.pendingCount == 1)
        await rig.clock.advance(by: .seconds(5))
        #expect(await rig.next() == ["n 50"])
        #expect(rig.texts().isEmpty)
    }

    /// The program's last word, also when it said the same before the burst.
    @Test func theLastOfABurstArrivesAlsoWhenItWentThroughBefore() async throws {
        let rig = Rig()
        rig.send("1", "2", "3", "4", "ask", "6", "ask")
        #expect(await rig.next() == ["1", "2", "3", "4", "ask"])
        try #require(await rig.clock.waitForSleepers(1))
        await rig.clock.advance(by: .seconds(5))
        #expect(await rig.next() == ["ask"])
    }

    @Test func aSteadyFloodIsLimited() {
        var flood = AlertFlood()
        var passed: [Int] = []
        // Ten a second, for a minute.
        for tick in 0..<600 {
            let now = Duration.milliseconds(tick * 100)
            if flood.release(at: now) != nil { passed.append(tick) }
            if flood.passes(Self.note("n \(tick)"), at: now) { passed.append(tick) }
        }
        for start in passed { #expect(passed.count { $0 >= start && $0 < start + 50 } <= AlertFlood.limit) }
        #expect(passed.count >= 50)
        #expect(flood.due != nil)
    }

    @Test func bellsAreOneASecond() async throws {
        let rig = Rig()
        rig.relay.add([.bell, .bell])
        rig.relay.add([.bell])
        #expect(await rig.next() == ["bell"])
        rig.relay.add([.bell])
        #expect(rig.announced.buffered.isEmpty)
        // A notification doesn't wait for the bell's turn, and takes it along.
        rig.send("ask")
        #expect(await rig.next() == ["bell", "ask"])
    }

    @Test func closingTheTabCancelsTheWait() async throws {
        let rig = Rig()
        for number in 1...6 { rig.send("\(number)") }
        _ = await rig.next()
        try #require(await rig.clock.waitForSleepers(1))
        rig.relay.close()
        #expect(rig.clock.pendingCount == 0)
        rig.send("7")
        #expect(rig.texts().isEmpty)
        #expect(rig.announced.buffered.isEmpty)
    }
}
