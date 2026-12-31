// MemoryPressureMonitorTests.swift

@testable import BattyHostTestSupport
import Dispatch
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
private final class FakeMemoryPressureEventSource: MemoryPressureEventSource {
    private(set) var startCount = 0
    private var handler: (@MainActor (MemoryPressureLevel) -> Void)?

    func start(_ handler: @escaping @MainActor (MemoryPressureLevel) -> Void) {
        startCount += 1
        self.handler = handler
    }

    func cancel() { handler = nil }

    func send(_ level: MemoryPressureLevel) { handler?(level) }
}

@MainActor
struct MemoryPressureMonitorTests {
    private let source = FakeMemoryPressureEventSource()
    private let clock = TestClock()
    private let counts = Counts()

    @MainActor
    private final class Counts {
        var redraws = 0
        var releases = 0
    }

    private func makeMonitor() -> MemoryPressureMonitor {
        let counts = counts
        return MemoryPressureMonitor(
            source: source,
            clock: clock,
            redraw: { counts.redraws += 1; return 1 },
            release: { counts.releases += 1 }
        )
    }

    @Test func startIsInertUntilAnEvent() {
        let monitor = makeMonitor()
        monitor.start()
        #expect(counts.redraws == 0)
        #expect(counts.releases == 0)
        #expect(clock.pendingCount == 0)
        #expect(!monitor.isRepeatingForTesting)
    }

    @Test func startIsIdempotent() {
        let monitor = makeMonitor()
        monitor.start()
        monitor.start()
        #expect(source.startCount == 1)
    }

    @Test func aWarningEventRedrawsAndReleases() {
        let monitor = makeMonitor()
        monitor.start()
        source.send(.warning)
        #expect(counts.redraws == 1)
        #expect(counts.releases == 1)
        #expect(monitor.isRepeatingForTesting)
    }

    @Test func aCriticalEventRedrawsAndReleases() {
        let monitor = makeMonitor()
        monitor.start()
        source.send(.critical)
        #expect(counts.redraws == 1)
        #expect(counts.releases == 1)
        #expect(monitor.isRepeatingForTesting)
    }

    @Test func elevatedPressureRedrawsAgainEachIntervalWithoutReleasing() async {
        let monitor = makeMonitor()
        monitor.start()
        source.send(.warning)
        #expect(await clock.waitForSleepers(1))
        _ = await clock.advance(by: MemoryPressureMonitor.repeatInterval)
        #expect(await clock.waitForSleepers(1))
        #expect(counts.redraws == 2)
        _ = await clock.advance(by: MemoryPressureMonitor.repeatInterval)
        #expect(await clock.waitForSleepers(1))
        #expect(counts.redraws == 3)
        #expect(counts.releases == 1)
        source.send(.normal)
    }

    @Test func repeatedElevatedEventsKeepOneRepeatLoop() async {
        let monitor = makeMonitor()
        monitor.start()
        source.send(.warning)
        source.send(.critical)
        #expect(await clock.waitForSleepers(1))
        #expect(clock.pendingCount == 1)
        #expect(counts.releases == 2)
        source.send(.normal)
    }

    @Test func aNormalEventRedrawsOnceAndStopsRepeating() async {
        let monitor = makeMonitor()
        monitor.start()
        source.send(.warning)
        #expect(await clock.waitForSleepers(1))
        source.send(.normal)
        #expect(counts.redraws == 2)
        #expect(counts.releases == 1)
        #expect(clock.pendingCount == 0)
        #expect(!monitor.isRepeatingForTesting)
        _ = await clock.advance(by: MemoryPressureMonitor.repeatInterval * 3)
        #expect(counts.redraws == 2)
    }

    @Test func levelMapsFromDispatchEvents() {
        #expect(MemoryPressureLevel(DispatchSource.MemoryPressureEvent.normal) == .normal)
        #expect(MemoryPressureLevel(DispatchSource.MemoryPressureEvent.warning) == .warning)
        #expect(MemoryPressureLevel(DispatchSource.MemoryPressureEvent.critical) == .critical)
        #expect(MemoryPressureLevel([.warning, .critical]) == .critical)
    }
}
