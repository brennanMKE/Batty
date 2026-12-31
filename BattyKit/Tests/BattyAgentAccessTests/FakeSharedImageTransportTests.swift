// FakeSharedImageTransportTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

nonisolated struct FakeSharedImageTransportTests {

    @Test func waitForHeldReadSeesAReadThatArrivedFirst() async throws {
        let fake = FakeSharedImageTransport()
        fake.put(Data([1]), digest: "d")
        fake.holdReads()
        let reader = Task { try await fake.read(digest: "d") }
        let held = await fake.waitForHeldRead()
        #expect(held)
        fake.releaseReads()
        #expect(try await reader.value == Data([1]))
    }

    @Test func waitForHeldReadIsResumedByALaterRead() async throws {
        let fake = FakeSharedImageTransport()
        fake.put(Data([2]), digest: "d")
        fake.holdReads()
        let waiter = Task { await fake.waitForHeldRead() }
        let reader = Task { try await fake.read(digest: "d") }
        #expect(await waiter.value)
        fake.releaseReads()
        #expect(try await reader.value == Data([2]))
    }

    @Test func waitForHeldReadFailsWithNoProgress() async {
        let fake = FakeSharedImageTransport()
        let manual = ManualProgressGuardScheduler()
        fake.holdReads()
        let waiter = Task { await fake.waitForHeldRead(scheduler: manual.scheduler) }
        await manual.waitForPendingTimer()
        manual.runMainBlocks()
        manual.fireTimers()
        manual.runMainBlocks()
        manual.fireTimers()
        #expect(await waiter.value == false)
        #expect(fake.lastCall == nil)
    }

    @Test func waitForHeldReadOutlastsABackloggedMainQueue() async throws {
        let fake = FakeSharedImageTransport()
        let manual = ManualProgressGuardScheduler()
        fake.put(Data([3]), digest: "d")
        fake.holdReads()
        let waiter = Task { await fake.waitForHeldRead(scheduler: manual.scheduler) }
        await manual.waitForPendingTimer()
        for _ in 0..<10 { manual.fireTimers() }
        #expect(manual.pendingTimerCount == 1)
        let reader = Task { try await fake.read(digest: "d") }
        #expect(await waiter.value)
        fake.releaseReads()
        #expect(try await reader.value == Data([3]))
    }

    @Test func waitForHeldReadReArmsOnATransportCall() async throws {
        let fake = FakeSharedImageTransport()
        let manual = ManualProgressGuardScheduler()
        fake.put(Data([4]), digest: "d")
        fake.holdReads()
        let waiter = Task { await fake.waitForHeldRead(scheduler: manual.scheduler) }
        await manual.waitForPendingTimer()
        manual.runMainBlocks()
        manual.fireTimers()
        _ = await fake.availability()
        manual.runMainBlocks()
        manual.fireTimers()
        manual.runMainBlocks()
        manual.fireTimers()
        #expect(manual.pendingTimerCount == 1)
        let reader = Task { try await fake.read(digest: "d") }
        #expect(await waiter.value)
        fake.releaseReads()
        #expect(try await reader.value == Data([4]))
    }
}
