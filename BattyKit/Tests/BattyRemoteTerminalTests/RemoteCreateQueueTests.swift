// RemoteCreateQueueTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// The line of Tabs that need a new terminal on one server (#1224).
nonisolated struct RemoteCreateQueueTests {
    static func usage(remaining: Int, refill: Int = 10) -> TerminalUsage {
        TerminalUsage(active: 1, activeLimit: 64, agentActive: 0, agentLimit: 16, createsRemaining: remaining, refillSeconds: refill,
                      server: ServerUsage(active: 1, limit: 128))
    }

    /// One Tab that asks for a turn.
    private final class Asker: Sendable {
        let tabID = UUID()
        let turns = AsyncMailbox<RemoteCreateQueue.Turn?>()
        let waits = AsyncMailbox<RemoteCreateWait>()
        let task: Task<Void, Never>

        init(_ queue: RemoteCreateQueue, pin: String = "aa", kind: RemoteCreateQueue.Kind = .projectSlot) {
            let (tabID, turns, waits) = (tabID, turns, waits)
            task = Task {
                turns.put(await queue.turn(pin: pin, tabID: tabID, kind: kind) { wait, _ in waits.put(wait) })
            }
        }

        func turn() async throws -> RemoteCreateQueue.Turn {
            try #require(await turns.next() ?? nil)
        }
    }

    private let clock = TestClock()
    private let queue: RemoteCreateQueue

    init() { queue = RemoteCreateQueue(clock: clock) }

    /// A first Tab is refused, so the server is paused for 10 seconds.
    private func pause() async throws {
        let first = Asker(queue)
        queue.finish(try await first.turn(), .refusedForNow(.rate(seconds: 10)))
        queue.leave(pin: "aa", tabID: first.tabID)
        try #require(await clock.waitForSleepers(1))
    }

    private func rate(_ seconds: Int) -> RemoteCreateWait { RemoteCreateWait(reason: .rate, seconds: seconds) }

    @Test func threeStartAtOnceAndTheRestAsTheServerAllows() async throws {
        for remaining in [2, 1, 0] {
            let turn = try await Asker(queue).turn()
            #expect(!turn.waited)
            queue.finish(turn, .created(Self.usage(remaining: remaining)))
        }
        try #require(await clock.waitForSleepers(1))
        let fourth = Asker(queue)
        #expect(await fourth.waits.next() == rate(10))
        #expect(await clock.advance(by: .seconds(9)) == 0)
        #expect(await clock.advance(by: .seconds(1)) == 1)
        let turn = try await fourth.turn()
        #expect(turn.waited)
        queue.finish(turn, .created(nil))
        #expect(clock.pendingCount == 0)
    }

    @Test func onlyOneAsksWhenAPauseEnds() async throws {
        try await pause()
        var askers: [Asker] = []
        for seconds in [10, 20, 30] {
            let asker = Asker(queue)
            askers.append(asker)
            #expect(await asker.waits.next() == rate(seconds))
        }
        await clock.advance(by: .seconds(10))
        let turn = try await askers[0].turn()
        #expect(queue.waitingForTesting(pin: "aa") == [askers[1].tabID, askers[2].tabID])
        queue.finish(turn, .created(Self.usage(remaining: 0)))
        #expect(await askers[1].waits.next { $0 == rate(10) } != nil)
        askers.forEach { $0.task.cancel() }
    }

    @Test func aRestartingServerIsAskedLessAndLess() async throws {
        let asker = Asker(queue)
        var turn = try await asker.turn()
        for seconds in [1, 2, 4, 8, 16, 30, 30] {
            queue.finish(turn, .refusedForNow(.restarting))
            try #require(await clock.waitForSleepers(1))
            let next = Asker(queue)
            #expect(await next.waits.next() == RemoteCreateWait(reason: .restarting, seconds: seconds))
            #expect(await clock.advance(by: .seconds(seconds)) == 1)
            turn = try await next.turn()
        }
        queue.finish(turn, .created(nil))
        queue.finish(try await Asker(queue).turn(), .refusedForNow(.restarting))
        try #require(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(1)) == 1)
    }

    @Test func aTabOnScreenGoesFirst() async throws {
        try await pause()
        let first = Asker(queue)
        _ = await first.waits.next()
        let second = Asker(queue)
        _ = await second.waits.next()
        queue.setOnScreen(false, tabID: first.tabID)
        #expect(queue.waitingForTesting(pin: "aa") == [second.tabID, first.tabID])
        await clock.advance(by: .seconds(10))
        queue.finish(try await second.turn(), .other)
        queue.finish(try await first.turn(), .other)
    }

    @Test func aNewRemoteTerminalGoesBeforeProjectTabs() async throws {
        try await pause()
        let slot = Asker(queue)
        _ = await slot.waits.next()
        let byHand = Asker(queue, kind: .byHand)
        #expect(await byHand.waits.next() == rate(10))
        #expect(await slot.waits.next() == rate(20))
        await clock.advance(by: .seconds(10))
        queue.finish(try await byHand.turn(), .other)
        queue.finish(try await slot.turn(), .other)
    }

    @Test func aTabThatLeavesFreesItsPlace() async throws {
        try await pause()
        let first = Asker(queue)
        _ = await first.waits.next()
        let second = Asker(queue)
        #expect(await second.waits.next() == rate(20))
        queue.leave(pin: "aa", tabID: first.tabID)
        #expect(await first.turns.next() == .some(nil))
        #expect(await second.waits.next() == rate(10))
        await clock.advance(by: .seconds(10))
        queue.finish(try await second.turn(), .other)
    }

    @Test func aCancelledTurnIsPassedOn() async throws {
        try await pause()
        let first = Asker(queue)
        _ = await first.waits.next()
        let second = Asker(queue)
        _ = await second.waits.next()
        first.task.cancel()
        #expect(await first.turns.next() == .some(nil))
        #expect(await second.waits.next() == rate(10))
        await clock.advance(by: .seconds(10))
        let turn = try await second.turn()
        queue.finish(turn, .other)
        // An old turn ends nothing a second time.
        let third = try await Asker(queue).turn()
        queue.finish(turn, .refusedForNow(.rate(seconds: 5)))
        #expect(clock.pendingCount == 0)
        queue.finish(third, .other)
    }

    /// Tells whether a call comes from inside `cancel()`.
    private final class CancelProbe: Sendable {
        private static let key = "RemoteCreateQueueTests.cancelling"

        func cancel(_ task: Task<Void, Never>) {
            Thread.current.threadDictionary[Self.key] = true
            task.cancel()
            Thread.current.threadDictionary.removeObject(forKey: Self.key)
        }

        var isInside: Bool { Thread.current.threadDictionary[Self.key] != nil }
    }

    /// A bridge cancels its ask while it holds its lock.
    @Test func cancellingATurnCallsNobodyBeforeItReturns() async throws {
        try await pause()
        let first = Asker(queue)
        _ = await first.waits.next()
        let probe = CancelProbe()
        let told = AsyncMailbox<(RemoteCreateWait, Bool)>()
        let (queue, secondID) = (queue, UUID())
        let second = Task {
            _ = await queue.turn(pin: "aa", tabID: secondID, kind: .projectSlot) { wait, _ in told.put((wait, probe.isInside)) }
        }
        #expect(await told.next()?.0 == rate(20))
        probe.cancel(first.task)
        let next = try #require(await told.next())
        #expect(next.0 == rate(10))
        #expect(!next.1)
        second.cancel()
    }

    @Test func twoServersDoNotWaitForEachOther() async throws {
        try await pause()
        let turn = try await Asker(queue, pin: "bb").turn()
        #expect(!turn.waited)
        queue.finish(turn, .created(nil))
    }

    @Test func theEstimateFollowsTheLine() async throws {
        try await pause()
        let first = Asker(queue)
        #expect(await first.waits.next() == rate(10))
        let second = Asker(queue)
        #expect(await second.waits.next() == rate(20))
        await clock.advance(by: .seconds(4))
        let third = Asker(queue)
        #expect(await third.waits.next() == rate(26))
        #expect(await first.waits.next() == rate(6))
        #expect(await second.waits.next() == rate(16))
        [first, second, third].forEach { $0.task.cancel() }
    }
}
