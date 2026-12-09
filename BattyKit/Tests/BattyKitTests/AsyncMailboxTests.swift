// AsyncMailboxTests.swift

import Foundation
import Testing

nonisolated struct AsyncMailboxTests {
    @Test func progressGuardedNextWaitsOutABackloggedMainQueue() async {
        let manual = ManualProgressGuardScheduler()
        let mailbox = AsyncMailbox<Int>(progressGuard: manual.scheduler)
        let next = Task { await mailbox.next() }
        await manual.waitForPendingTimer()

        manual.fireTimers()
        manual.fireTimers()
        mailbox.put(1)
        #expect(await next.value == 1)
    }

    @Test func progressGuardedNextReturnsNilAfterTwoQuietDrainedIntervals() async {
        let manual = ManualProgressGuardScheduler()
        let mailbox = AsyncMailbox<Int>(progressGuard: manual.scheduler)
        let next = Task { await mailbox.next() }
        await manual.waitForPendingTimer()

        manual.runMainBlocks()
        manual.fireTimers()
        await manual.waitForPendingTimer()
        manual.runMainBlocks()
        manual.fireTimers()
        #expect(await next.value == nil)

        mailbox.put(2)
        #expect(mailbox.buffered == [2])
    }

    @Test func bufferedValueIsReturnedWithoutArmingTheGuard() async {
        let manual = ManualProgressGuardScheduler()
        let mailbox = AsyncMailbox<Int>(progressGuard: manual.scheduler)
        mailbox.put(3)
        #expect(await mailbox.next() == 3)
        #expect(manual.pendingTimerCount == 0)
    }
}
