// AwaitBoundedTests.swift

import Foundation
import Testing

nonisolated struct AwaitBoundedTests {
    private func quietInterval(_ manual: ManualProgressGuardScheduler) {
        manual.runMainBlocks()
        manual.fireTimers()
    }

    @Test func valueWaitReturnsNilAtItsBoundAndCancelsTheOperation() async {
        let manual = ManualProgressGuardScheduler()
        let (neverYielding, continuation) = AsyncStream<Void>.makeStream()
        let cancelled = AsyncMailbox<Void>()
        let value = Task {
            await awaitBoundedValue(scheduler: manual.scheduler) { () -> Int in
                await withTaskCancellationHandler {
                    for await _ in neverYielding {}
                    return 1
                } onCancel: {
                    cancelled.put(())
                }
            }
        }
        await manual.waitForPendingTimer()
        quietInterval(manual)
        #expect(manual.pendingTimerCount == 1)
        quietInterval(manual)
        #expect(await value.value == nil)
        #expect(await cancelled.next() != nil)
        continuation.finish()
    }

    @Test func valueWaitReturnsTheValueWhenTheOperationFinishes() async {
        #expect(await awaitBoundedValue { 7 } == 7)
    }

    @Test func aBackloggedMainQueueDoesNotExpireTheWait() async {
        let manual = ManualProgressGuardScheduler()
        let (values, continuation) = AsyncStream<Int>.makeStream()
        let value = Task {
            await awaitBoundedValue(scheduler: manual.scheduler) { () -> Int in
                for await value in values { return value }
                return -1
            }
        }
        await manual.waitForPendingTimer()
        for _ in 0..<10 { manual.fireTimers() }
        #expect(manual.pendingTimerCount == 1)
        continuation.yield(7)
        #expect(await value.value == 7)
        continuation.finish()
    }

    @Test func awaitBoundedIsFalseAfterTwoQuietIntervals() async {
        let manual = ManualProgressGuardScheduler()
        let (neverYielding, continuation) = AsyncStream<Void>.makeStream()
        let finished = Task {
            await awaitBounded(scheduler: manual.scheduler) {
                for await _ in neverYielding {}
            }
        }
        await manual.waitForPendingTimer()
        quietInterval(manual)
        #expect(manual.pendingTimerCount == 1)
        quietInterval(manual)
        #expect(await finished.value == false)
        continuation.finish()
    }
}
