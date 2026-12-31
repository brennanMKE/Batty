// CommandWaiterTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
struct CommandWaiterTests {
    private let timeout: Duration = .seconds(600)
    private let startTimeout: Duration = .seconds(30)

    private func start(_ tab: FakeCommandWaitTab, clock: TestClock) async -> Task<CommandWaitOutcome, Never> {
        let task = Task { @MainActor in
            await CommandWaiter.run("make test", on: tab, timeout: timeout, startTimeout: startTimeout, clock: clock)
        }
        await tab.waitUntilArmed()
        return task
    }

    @Test func exitCodeComesFromTheFirstFinishAfterTyping() async {
        let tab = FakeCommandWaitTab()
        let task = await start(tab, clock: TestClock())
        #expect(tab.armed == "make test")
        tab.fireWillType()
        tab.fireFinished(3, 1_500_000_000)
        #expect(await task.value == .exited(exitCode: 3, durationNanos: 1_500_000_000))
    }

    @Test func finishBeforeTypingIsIgnored() async {
        let tab = FakeCommandWaitTab()
        let task = await start(tab, clock: TestClock())
        tab.fireFinished(9, 1)
        tab.fireWillType()
        tab.fireFinished(0, 2)
        #expect(await task.value == .exited(exitCode: 0, durationNanos: 2))
    }

    @Test func laterFinishesAreIgnored() async {
        let tab = FakeCommandWaitTab()
        let task = await start(tab, clock: TestClock())
        tab.fireWillType()
        tab.fireFinished(1, 5)
        tab.fireFinished(2, 6)
        #expect(await task.value == .exited(exitCode: 1, durationNanos: 5))
    }

    @Test func timeoutAfterTypingReportsTimedOut() async {
        let tab = FakeCommandWaitTab()
        let clock = TestClock()
        let task = await start(tab, clock: clock)
        tab.fireWillType()
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: timeout)
        #expect(await task.value == .timedOut)
    }

    @Test func startBoundBeforeTypingReportsShellNotReady() async {
        let tab = FakeCommandWaitTab()
        let clock = TestClock()
        let task = await start(tab, clock: clock)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: startTimeout)
        #expect(await task.value == .shellNotReady)
    }

    @Test func timeoutCountsFromWhenTheCommandIsTyped() async {
        let tab = FakeCommandWaitTab()
        let clock = TestClock()
        let task = await start(tab, clock: clock)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: startTimeout - .milliseconds(1)) == 0)
        tab.fireWillType()
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: timeout - .milliseconds(1)) == 0)
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        #expect(await task.value == .timedOut)
    }

    @Test func theStartBoundIsCancelledOnceTheCommandIsTyped() async {
        let tab = FakeCommandWaitTab()
        let clock = TestClock()
        let task = await start(tab, clock: clock)
        #expect(await clock.waitForSleepers(1))
        tab.fireWillType()
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: startTimeout) == 0)
        tab.fireFinished(0, 1)
        #expect(await task.value == .exited(exitCode: 0, durationNanos: 1))
    }

    @Test func closingTheTabEndsTheWait() async {
        let tab = FakeCommandWaitTab()
        let task = await start(tab, clock: TestClock())
        tab.fireWillType()
        tab.fireClosed()
        #expect(await task.value == .tabClosed)
    }

    @Test func abandonedDeliveryReportsNotStarted() async {
        let tab = FakeCommandWaitTab()
        let task = await start(tab, clock: TestClock())
        tab.fireAbandoned()
        #expect(await task.value == .notStarted)
    }

    @Test func refusedInputReportsNotStarted() async {
        let tab = FakeCommandWaitTab()
        let task = await start(tab, clock: TestClock())
        tab.fireWillType()
        tab.fireRefused()
        #expect(await task.value == .notStarted)
    }

    @Test func cancellationEndsTheWaitAndLeavesTheTabAlone() async {
        let tab = FakeCommandWaitTab()
        let clock = TestClock()
        let task = await start(tab, clock: clock)
        tab.fireWillType()
        #expect(await clock.waitForSleepers(1))
        task.cancel()
        #expect(await task.value == .cancelled)
        #expect(tab.armCount == 1)
        #expect(tab.runObserverCount == 0)
        #expect(tab.closedObserverCount == 0)
        #expect(await clock.advance(by: timeout) == 0)
    }

    @Test func observersAreRemovedAfterEveryOutcome() async {
        let drivers: [(FakeCommandWaitTab) -> Void] = [
            { $0.fireWillType(); $0.fireFinished(0, 0) },
            { $0.fireClosed() },
            { $0.fireAbandoned() },
            { $0.fireWillType(); $0.fireRefused() },
        ]
        for drive in drivers {
            let tab = FakeCommandWaitTab()
            let task = await start(tab, clock: TestClock())
            #expect(tab.runObserverCount == 1)
            #expect(tab.closedObserverCount == 1)
            drive(tab)
            _ = await task.value
            #expect(tab.runObserverCount == 0)
            #expect(tab.closedObserverCount == 0)
        }
    }

    // MARK: - wait (#0710)

    private func startWait(_ tab: FakeCommandWaitTab, clock: TestClock, observers: Int = 1) async -> Task<CommandWaitOutcome, Never> {
        let task = Task { @MainActor in
            await CommandWaiter.wait(on: tab, timeout: timeout, startTimeout: startTimeout, clock: clock)
        }
        await tab.waitUntilObserved(observers)
        return task
    }

    @Test func waitOnAnExitedCommandReturnsAtOnce() async {
        let tab = FakeCommandWaitTab()
        tab.run.beginTyped(command: "make")
        tab.fireWillType()
        tab.fireFinished(3, 5)
        let outcome = await CommandWaiter.wait(on: tab, timeout: timeout, startTimeout: startTimeout, clock: TestClock())
        #expect(outcome == .exited(exitCode: 3, durationNanos: 5))
        #expect(tab.runObserverCount == 0)
    }

    @Test func waitOnANotRunCommandReportsNotStarted() async {
        let tab = FakeCommandWaitTab()
        tab.run.beginTyped(command: "make")
        tab.fireAbandoned()
        #expect(await CommandWaiter.wait(on: tab, timeout: timeout, startTimeout: startTimeout, clock: TestClock()) == .notStarted)
    }

    @Test func waitOnARunningCommandCountsTheTimeoutFromTheCall() async {
        let clock = TestClock()
        let tab = FakeCommandWaitTab(clock: clock)
        tab.run.beginTyped(command: "make")
        tab.fireWillType()
        let task = await startWait(tab, clock: clock)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: timeout - .milliseconds(1)) == 0)
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        #expect(await task.value == .timedOut)
    }

    @Test func waitOnAPendingCommandAppliesTheStartBoundThenTheTimeout() async {
        let clock = TestClock()
        let tab = FakeCommandWaitTab(clock: clock)
        tab.run.beginTyped(command: "make")
        let task = await startWait(tab, clock: clock)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: startTimeout - .milliseconds(1)) == 0)
        tab.fireWillType()
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: timeout - .milliseconds(1)) == 0)
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        #expect(await task.value == .timedOut)
    }

    @Test func waitOnAPendingCommandThatNeverStartsReportsShellNotReady() async {
        let clock = TestClock()
        let tab = FakeCommandWaitTab(clock: clock)
        tab.run.beginTyped(command: "make")
        let task = await startWait(tab, clock: clock)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: startTimeout)
        #expect(await task.value == .shellNotReady)
    }

    @Test func waitAfterATimedOutRunReturnsTheLaterExit() async {
        let clock = TestClock()
        let tab = FakeCommandWaitTab(clock: clock)
        let first = await start(tab, clock: clock)
        tab.fireWillType()
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: timeout)
        #expect(await first.value == .timedOut)
        let second = await startWait(tab, clock: clock)
        tab.fireFinished(3, 7)
        #expect(await second.value == .exited(exitCode: 3, durationNanos: 7))
    }

    @Test func waitArmsNothing() async {
        let tab = FakeCommandWaitTab()
        tab.run.beginTyped(command: "make")
        tab.fireWillType()
        let task = await startWait(tab, clock: TestClock())
        tab.fireFinished(0, 1)
        _ = await task.value
        #expect(tab.armCount == 0)
        #expect(tab.calls.isEmpty)
    }

    @Test func twoConcurrentWaitsBothSeeTheExit() async {
        let tab = FakeCommandWaitTab()
        tab.run.beginTyped(command: "make")
        tab.fireWillType()
        let clock = TestClock()
        let first = Task { @MainActor in await CommandWaiter.wait(on: tab, timeout: timeout, startTimeout: startTimeout, clock: clock) }
        let second = Task { @MainActor in await CommandWaiter.wait(on: tab, timeout: timeout, startTimeout: startTimeout, clock: clock) }
        await tab.waitUntilObserved(2)
        tab.fireFinished(4, 9)
        #expect(await first.value == .exited(exitCode: 4, durationNanos: 9))
        #expect(await second.value == .exited(exitCode: 4, durationNanos: 9))
    }

    @Test func aTimedOutWaitCanBeCalledAgain() async {
        let clock = TestClock()
        let tab = FakeCommandWaitTab(clock: clock)
        tab.run.beginTyped(command: "make")
        tab.fireWillType()
        let first = await startWait(tab, clock: clock)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: timeout)
        #expect(await first.value == .timedOut)
        #expect(tab.runObserverCount == 0)
        let second = await startWait(tab, clock: clock)
        tab.fireFinished(0, 2)
        #expect(await second.value == .exited(exitCode: 0, durationNanos: 2))
    }
}
