// AwaitBoundedTests.swift

import Foundation
import Testing

nonisolated struct AwaitBoundedTests {
    @Test func valueWaitReturnsNilAtItsBoundAndCancelsTheOperation() async {
        let (neverYielding, continuation) = AsyncStream<Void>.makeStream()
        let cancelled = AsyncMailbox<Void>()
        // The negative test: the 0.2 s guard firing is the behavior under test.
        let value = await awaitBoundedValue(bound: 0.2) { () -> Int in
            await withTaskCancellationHandler {
                for await _ in neverYielding {}
                return 1
            } onCancel: {
                cancelled.put(())
            }
        }
        #expect(value == nil)
        #expect(await cancelled.next() != nil)
        continuation.finish()
    }

    @Test func valueWaitReturnsTheValueWhenTheOperationFinishes() async {
        #expect(await awaitBoundedValue { 7 } == 7)
    }
}
