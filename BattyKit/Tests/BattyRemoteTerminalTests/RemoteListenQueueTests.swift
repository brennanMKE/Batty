// RemoteListenQueueTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// The line of restored Tabs that listen before they are shown (#1253).
nonisolated struct RemoteListenQueueTests {
    private final class Tab: RemoteListener, @unchecked Sendable {
        let id = UUID()
        /// Each time it is asked, for tests that await a retry.
        let asked = AsyncMailbox<Void>()
        private let lock = NSLock()
        private var done: [@Sendable (RemoteListenOutcome) -> Void] = []
        private var count = 0

        /// How often it was asked to listen.
        var asks: Int { lock.withLock { count } }

        func listen(_ done: @escaping @Sendable (RemoteListenOutcome) -> Void) {
            lock.withLock {
                count += 1
                self.done.append(done)
            }
            asked.put(())
        }

        func finish(_ outcome: RemoteListenOutcome) {
            let next = lock.withLock { done.isEmpty ? nil : done.removeFirst() }
            next?(outcome)
        }
    }

    private let clock = TestClock()
    private let queue: RemoteListenQueue

    init() { queue = RemoteListenQueue(clock: clock) }

    private func tabs(_ count: Int, pin: String = "aa") -> [Tab] {
        (0..<count).map { _ in
            let tab = Tab()
            queue.add(tab, pin: pin, tabID: tab.id)
            return tab
        }
    }

    private func asks(_ tabs: [Tab]) -> [Int] { tabs.map(\.asks) }

    @Test func fourAtATimeForEachServer() {
        let tabs = tabs(6)
        queue.open(pins: ["aa"])
        #expect(asks(tabs) == [1, 1, 1, 1, 0, 0])
        tabs[1].finish(.live(.controller))
        #expect(asks(tabs) == [1, 1, 1, 1, 1, 0])
        tabs[0].finish(.over)
        #expect(asks(tabs) == [1, 1, 1, 1, 1, 1])
        tabs[2].finish(.later)
        #expect(asks(tabs) == [1, 1, 1, 1, 1, 1])
    }

    @Test func nothingStartsBeforeTheListLoads() {
        let tabs = tabs(2)
        #expect(asks(tabs) == [0, 0])
        #expect(queue.waitingForTesting(pin: "aa") == tabs.map(\.id))
        queue.open(pins: ["aa"])
        #expect(asks(tabs) == [1, 1])
    }

    /// The list is replaced after a rename, a pairing and each reload.
    @Test func openingAgainStartsNothingTwice() {
        let tabs = tabs(5)
        queue.open(pins: ["aa"])
        queue.open(pins: ["aa"])
        #expect(asks(tabs) == [1, 1, 1, 1, 0])
        tabs[0].finish(.live(.controller))
        queue.open(pins: ["aa"])
        #expect(asks(tabs) == [1, 1, 1, 1, 1])
    }

    @Test func openingAgainKeepsTheBackoff() async throws {
        let tabs = tabs(1)
        queue.open(pins: ["aa"])
        tabs[0].finish(.unreachable)
        try #require(await clock.waitForSleepers(1))
        queue.open(pins: ["aa"])
        #expect(asks(tabs) == [1])
        #expect(clock.pendingCount == 1)
    }

    @Test func aRefusedTabIsAskedAgainWhenTheListLoads() {
        let tabs = tabs(1)
        queue.open(pins: ["aa"])
        tabs[0].finish(.later)
        #expect(asks(tabs) == [1])
        queue.open(pins: ["aa"])
        #expect(asks(tabs) == [2])
    }

    @Test func aClearedListStopsTheLine() async throws {
        let tabs = tabs(5)
        queue.open(pins: ["aa"])
        tabs[0].finish(.unreachable)
        try #require(await clock.waitForSleepers(1))
        queue.close()
        #expect(clock.pendingCount == 0)
        tabs[1].finish(.live(.controller))
        #expect(asks(tabs) == [1, 1, 1, 1, 0])
        queue.open(pins: ["aa"])
        #expect(asks(tabs) == [2, 1, 1, 1, 1])
    }

    @Test func tabsOnScreenGoLast() {
        let tabs = tabs(6)
        queue.setOnScreen(true, pin: "aa", tabID: tabs[0].id)
        queue.open(pins: ["aa"])
        #expect(asks(tabs) == [0, 1, 1, 1, 1, 0])
        #expect(queue.waitingForTesting(pin: "aa") == [tabs[5].id, tabs[0].id])
    }

    @Test func aShownTabLeavesTheLine() {
        let tabs = tabs(6)
        queue.leave(pin: "aa", tabID: tabs[4].id)
        queue.open(pins: ["aa"])
        #expect(asks(tabs) == [1, 1, 1, 1, 0, 0])
        // One that was opening gives its place to the next.
        queue.leave(pin: "aa", tabID: tabs[0].id)
        #expect(asks(tabs) == [1, 1, 1, 1, 0, 1])
        tabs[0].finish(.unreachable)
        #expect(clock.pendingCount == 0)
    }

    @Test func anUnreachableServerHasOneRetry() async throws {
        let tabs = tabs(6)
        queue.open(pins: ["aa"])
        for tab in tabs.prefix(4) { tab.finish(.unreachable) }
        try #require(await clock.waitForSleepers(1))
        #expect(clock.pendingCount == 1)
        #expect(asks(tabs) == [1, 1, 1, 1, 0, 0])
        #expect(await clock.advance(by: .seconds(1)) == 1)
        // Another Tab, in case only the first ones fail.
        try #require(await tabs[4].asked.next() != nil)
        #expect(asks(tabs) == [1, 1, 1, 1, 1, 0])
        tabs[4].finish(.live(.observer))
        #expect(asks(tabs).reduce(0, +) == 5 + 4)
    }

    @Test func afterTheLastRetryItWaitsForTheNetwork() async throws {
        let tabs = tabs(1)
        queue.open(pins: ["aa"])
        _ = await tabs[0].asked.next()
        tabs[0].finish(.unreachable)
        for (index, delay) in RemoteTerminalBridge.backoff.enumerated() {
            try #require(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: delay) == 1)
            try #require(await tabs[0].asked.next() != nil)
            #expect(asks(tabs) == [index + 2])
            tabs[0].finish(.unreachable)
        }
        #expect(clock.pendingCount == 0)
        let before = asks(tabs)[0]
        queue.networkAvailable()
        queue.networkAvailable()
        #expect(asks(tabs) == [before + 1])
    }

    // MARK: - The server answers another request (#1281)

    /// One finds out for all, and then the line goes on four at a time.
    @Test func anAnswerStartsAWaitingLine() {
        let tabs = tabs(6)
        queue.open(pins: ["aa"])
        for tab in tabs.prefix(4) { tab.finish(.unreachable) }
        queue.giveUpForTesting(pin: "aa")
        #expect(queue.waitingPins == ["aa"])
        queue.serverAnswered(pin: "aa")
        #expect(asks(tabs) == [1, 1, 1, 1, 1, 0])
        #expect(queue.waitingPins.isEmpty)
        queue.serverAnswered(pin: "aa")
        #expect(asks(tabs) == [1, 1, 1, 1, 1, 0])
        tabs[4].finish(.live(.controller))
        #expect(asks(tabs) == [2, 2, 2, 1, 1, 1])
    }

    @Test func aFailedTryAfterAnAnswerWaitsForTheNextOne() {
        let tabs = tabs(2)
        queue.open(pins: ["aa"])
        for tab in tabs { tab.finish(.unreachable) }
        queue.giveUpForTesting(pin: "aa")
        for asked in [[2, 1], [2, 2], [3, 2]] {
            queue.serverAnswered(pin: "aa")
            #expect(asks(tabs) == asked)
            for tab in tabs { tab.finish(.unreachable) }
            #expect(queue.waitingPins == ["aa"])
            #expect(clock.pendingCount == 0)
        }
    }

    @Test func anAnswerLeavesABackoffAndARefusalAlone() async throws {
        let away = tabs(1)
        let refused = tabs(1, pin: "bb")
        queue.open(pins: ["aa", "bb"])
        away[0].finish(.unreachable)
        refused[0].finish(.serverRefused)
        try #require(await clock.waitForSleepers(1))
        queue.serverAnswered(pin: "aa")
        queue.serverAnswered(pin: "bb")
        #expect(asks(away + refused) == [1, 1])
        #expect(clock.pendingCount == 1)
        #expect(queue.waitingPins.isEmpty)
    }

    @Test func anAnswerForOneServerLeavesTheOtherWaiting() {
        let here = tabs(1)
        let other = tabs(1, pin: "bb")
        queue.giveUpForTesting(pin: "aa")
        queue.giveUpForTesting(pin: "bb")
        // Opening asks once more, after which one failure is enough.
        queue.open(pins: ["aa", "bb"])
        for tab in here + other { tab.finish(.unreachable) }
        queue.serverAnswered(pin: "aa")
        #expect(asks(here + other) == [2, 1])
        #expect(queue.waitingPins == ["bb"])
    }

    @Test func anAnswerWhileOfflineStartsNothing() {
        let tabs = tabs(1)
        queue.open(pins: ["aa"])
        queue.networkUnavailable()
        tabs[0].finish(.unreachable)
        queue.serverAnswered(pin: "aa")
        #expect(asks(tabs) == [1])
        queue.networkAvailable()
        #expect(asks(tabs) == [2])
    }

    @Test func offlineNothingIsTriedUntilTheNetworkIsBack() {
        let tabs = tabs(5)
        queue.open(pins: ["aa"])
        queue.networkUnavailable()
        tabs[0].finish(.unreachable)
        tabs[1].finish(.live(.controller))
        #expect(clock.pendingCount == 0)
        #expect(asks(tabs) == [1, 1, 1, 1, 0])
        queue.networkAvailable()
        #expect(asks(tabs) == [2, 1, 1, 1, 1])
    }

    @Test func anAnswerForTheWholeServerEndsTheLine() {
        let tabs = tabs(6)
        queue.open(pins: ["aa"])
        tabs[0].finish(.serverRefused)
        tabs[1].finish(.serverRefused)
        #expect(asks(tabs) == [1, 1, 1, 1, 0, 0])
        #expect(clock.pendingCount == 0)
        queue.open(pins: ["aa"])
        #expect(asks(tabs).reduce(0, +) == 6)
    }

    @Test func anUnpairedServersTabsAreNotAsked() {
        let unpaired = tabs(1, pin: "bb")
        let paired = tabs(1)
        queue.open(pins: ["aa"])
        #expect(asks(unpaired) == [0])
        #expect(asks(paired) == [1])
    }

    @Test func oneServerDoesNotHoldUpAnother() {
        let slow = tabs(5, pin: "bb")
        let fast = tabs(5)
        queue.open(pins: ["aa", "bb"])
        slow[0].finish(.serverRefused)
        #expect(asks(slow) == [1, 1, 1, 1, 0])
        fast[0].finish(.live(.controller))
        #expect(asks(fast) == [1, 1, 1, 1, 1])
    }
}
