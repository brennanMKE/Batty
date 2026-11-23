// CommandRunTrackerTests.swift

import Foundation
import Testing
@testable import BattyKit

@MainActor
struct CommandRunTrackerTests {
    private let token = UUID()
    private var title: String { CommandExitNotice.reportTitle(token: token) }

    @Test func aTrackerStartsUntracked() {
        let tracker = CommandRunTracker(clock: TestClock())
        #expect(tracker.phase == .none)
        #expect(tracker.command == nil)
        tracker.surfaceAttached()
        tracker.willType()
        tracker.commandFinished(exitCode: 0, durationNanos: 1)
        #expect(tracker.phase == .none)
        #expect(tracker.exitReported(title: title, body: "0") == false)
    }

    @Test func aWrappedCommandIsPendingUntilTheSurfaceAttaches() {
        let tracker = CommandRunTracker(clock: TestClock())
        tracker.beginWrapped(command: "make", token: token)
        #expect(tracker.phase == .pending)
        #expect(tracker.command == "make")
    }

    @Test func surfaceAttachStartsAWrappedCommandAtTheClocksNow() async {
        let clock = TestClock()
        await clock.advance(by: .seconds(2))
        let tracker = CommandRunTracker(clock: clock)
        tracker.beginWrapped(command: "make", token: token)
        tracker.surfaceAttached()
        #expect(tracker.phase == .running(startedAt: clock.now))
        tracker.surfaceAttached()
        #expect(tracker.phase == .running(startedAt: clock.now))
    }

    @Test func ownExitReportRecordsTheStatusAndTheDurationSinceStart() async {
        let clock = TestClock()
        let tracker = CommandRunTracker(clock: clock)
        tracker.beginWrapped(command: "make", token: token)
        tracker.surfaceAttached()
        await clock.advance(by: .seconds(5))
        #expect(tracker.exitReported(title: title, body: "3\n"))
        #expect(tracker.phase == .exited(exitCode: 3, durationNanos: 5_000_000_000, endedAt: clock.now))
    }

    @Test func exitReportBeforeStartRecordsNoDuration() {
        let clock = TestClock()
        let tracker = CommandRunTracker(clock: clock)
        tracker.beginWrapped(command: "make", token: token)
        #expect(tracker.exitReported(title: title, body: "0"))
        #expect(tracker.phase == .exited(exitCode: 0, durationNanos: nil, endedAt: clock.now))
    }

    @Test func aForeignTokenIsNotConsumed() {
        let tracker = CommandRunTracker(clock: TestClock())
        tracker.beginWrapped(command: "make", token: token)
        tracker.surfaceAttached()
        #expect(tracker.exitReported(title: CommandExitNotice.reportTitle(token: UUID()), body: "0") == false)
        #expect(tracker.exitReported(title: "hello", body: "0") == false)
        if case .running = tracker.phase {} else { Issue.record("expected running, got \(tracker.phase)") }
    }

    @Test func aSecondExitReportIsNotConsumedAndTheFirstStatusIsKept() {
        let clock = TestClock()
        let tracker = CommandRunTracker(clock: clock)
        tracker.beginWrapped(command: "make", token: token)
        #expect(tracker.exitReported(title: title, body: "2"))
        #expect(tracker.exitReported(title: title, body: "9") == false)
        #expect(tracker.phase == .exited(exitCode: 2, durationNanos: nil, endedAt: clock.now))
    }

    @Test func aNonNumericBodyRecordsAnUnknownStatus() {
        let clock = TestClock()
        let tracker = CommandRunTracker(clock: clock)
        tracker.beginWrapped(command: "make", token: token)
        #expect(tracker.exitReported(title: title, body: "oops"))
        #expect(tracker.phase == .exited(exitCode: nil, durationNanos: nil, endedAt: clock.now))
    }

    @Test func typedCommandIgnoresCommandFinishedBeforeTyping() {
        let tracker = CommandRunTracker(clock: TestClock())
        tracker.beginTyped(command: "make")
        tracker.commandFinished(exitCode: 9, durationNanos: 1)
        #expect(tracker.phase == .pending)
    }

    @Test func typedCommandExitsOnTheFirstCommandFinishedAfterTyping() {
        let clock = TestClock()
        let tracker = CommandRunTracker(clock: clock)
        tracker.beginTyped(command: "make")
        tracker.willType()
        #expect(tracker.phase == .running(startedAt: clock.now))
        tracker.commandFinished(exitCode: 1, durationNanos: 5)
        tracker.commandFinished(exitCode: 2, durationNanos: 6)
        #expect(tracker.phase == .exited(exitCode: 1, durationNanos: 5, endedAt: clock.now))
    }

    @Test(arguments: [false, true])
    func refusedOrAbandonedDeliveryIsNotRun(afterTyping: Bool) {
        let tracker = CommandRunTracker(clock: TestClock())
        tracker.beginTyped(command: "make")
        if afterTyping { tracker.willType() }
        tracker.deliveryFailed()
        #expect(tracker.phase == .notRun)
        tracker.commandFinished(exitCode: 0, durationNanos: 1)
        #expect(tracker.phase == .notRun)
    }

    @Test func beginTypedOnAWrappedTrackerIsIgnored() {
        let tracker = CommandRunTracker(clock: TestClock())
        tracker.beginWrapped(command: "make", token: token)
        tracker.beginTyped(command: "other")
        tracker.willType()
        #expect(tracker.command == "make")
        #expect(tracker.phase == .pending)
    }

    @Test func observersSeeEachTransitionOnce() {
        let clock = TestClock()
        let tracker = CommandRunTracker(clock: clock)
        var seen: [CommandRunPhase] = []
        tracker.addObserver { seen.append($0) }
        tracker.beginWrapped(command: "make", token: token)
        tracker.surfaceAttached()
        tracker.surfaceAttached()
        _ = tracker.exitReported(title: title, body: "0")
        _ = tracker.exitReported(title: title, body: "0")
        #expect(seen == [.pending, .running(startedAt: clock.now), .exited(exitCode: 0, durationNanos: 0, endedAt: clock.now)])
    }

    @Test func aRemovedObserverIsNotCalled() {
        let tracker = CommandRunTracker(clock: TestClock())
        var calls = 0
        let id = tracker.addObserver { _ in calls += 1 }
        tracker.removeObserver(id)
        tracker.beginTyped(command: "make")
        #expect(calls == 0)
        #expect(tracker.observerCount == 0)
    }
}
