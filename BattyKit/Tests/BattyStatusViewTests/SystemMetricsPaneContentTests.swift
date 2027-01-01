// SystemMetricsPaneContentTests.swift

@testable import BattyHostTestSupport
import BelfryProtocol
import Foundation
import Observation
import Testing
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyKitTestSupport

/// Records sampler creation/sampling activity independent of
/// `SystemMetricsPaneContent`'s own lifetime — the same "ledger" pattern
/// `PaneContentLifecycleTests.WatcherLedger` uses, applied to this
/// conformer's real resource: `docs/design/system-metrics-view.md` §4's
/// "discard the sampler (and its delta state) on hide, rebuild fresh on
/// show" contract. `createCount` proves a fresh sampler is built on every
/// `active`-entry; `sampleCallCount` proves sampling only happens while
/// `.active`.
@MainActor
private final class SamplerLedger {
    private(set) var createCount = 0
    private(set) var sampleCallCount = 0

    func recordCreate() { createCount += 1 }
    func recordSample() { sampleCallCount += 1 }
}

@MainActor
private final class FakeSystemMetricsSampler: SystemMetricsSampling {
    let ledger: SamplerLedger
    /// Given the 1-based sample number; `nil` returns `.empty`.
    let processes: ((Int) -> [ProcessRow])?
    /// The core count of a sample with processes, by the same number.
    let cores: (Int) -> Int

    init(ledger: SamplerLedger, processes: ((Int) -> [ProcessRow])? = nil, cores: @escaping (Int) -> Int = { _ in 0 }) {
        self.ledger = ledger
        self.cores = cores
        self.processes = processes
        ledger.recordCreate()
    }

    func sampleOnce() async -> SystemMetricsSnapshot {
        ledger.recordSample()
        guard let processes else { return .empty }
        return SystemMetricsSnapshot(
            thermalState: .nominal,
            smc: .unavailable,
            cpu: CPUReading(aggregatePercent: nil, perCorePercent: nil, coreCount: cores(ledger.sampleCallCount)),
            memory: .unavailable,
            loadAverage: .zero,
            processes: processes(ledger.sampleCallCount),
            sampledAt: Date()
        )
    }
}

private nonisolated final class ProcessSortChangeFlag: @unchecked Sendable {
    var fired = false
}

/// Out of order for every sort key; values shift with the sample number.
private func unorderedProcesses(sample: Int) -> [ProcessRow] {
    [
        ProcessRow(pid: 30, name: "charlie", path: nil, cpuPercent: Double(5 + sample), physFootprintBytes: 2_000),
        ProcessRow(pid: 10, name: "Bravo", path: nil, cpuPercent: 50, physFootprintBytes: UInt64(9_000 + sample)),
        ProcessRow(pid: 20, name: "alpha", path: nil, cpuPercent: 1, physFootprintBytes: 4_000),
    ]
}

/// `Thread.isMainThread` itself is unavailable to reference directly from
/// an `async` function (Foundation marks it `NS_SWIFT_UNAVAILABLE_FROM_ASYNC`,
/// guarding against reading thread identity *across* a suspension point) —
/// wrapping the read in a plain, non-async `nonisolated` function sidesteps
/// that without reintroducing the problem it guards against: this call
/// never spans an `await`, so the snapshot it takes is exactly "what thread
/// is executing this line right now," which is what the test needs.
private nonisolated func currentThreadIsMain() -> Bool {
    Thread.isMainThread
}

/// Records which thread `sampleOnce()` actually executed on — the
/// regression pin for #0350: a plain (non-`@MainActor`) `actor` runs its
/// isolated methods on its own executor, never the main thread, so this
/// is a deterministic architectural fact, not a timing race, and needs no
/// sleep/clock assertion to check.
private actor ThreadRecordingSampler: SystemMetricsSampling {
    private(set) var ranOnMainThread: Bool?

    func sampleOnce() async -> SystemMetricsSnapshot {
        ranOnMainThread = currentThreadIsMain()
        return .empty
    }
}

/// A sampler whose `sampleOnce()` suspends until the test explicitly
/// releases it — lets a test deterministically observe "a sample is in
/// flight" (via `waitUntilStarted()`) before driving a hide/teardown, then
/// let the stale sample complete afterward. No sleeps, no polling: both
/// waits are continuation-based, so there's nothing timing-flaky about the
/// ordering this proves.
///
/// **Handles more than one concurrent caller.** `setUp(visible: true)`/
/// `setVisible(true)` both start `SystemMetricsPaneContent`'s own periodic
/// `Task`, whose first iteration calls `sampleOnce()` immediately — so a
/// test that also drives `performTick()` explicitly ends up with *two*
/// in-flight calls against the same gate, not one. A single
/// `CheckedContinuation?` var overwritten by the second caller drops the
/// first continuation unresumed ("SWIFT TASK CONTINUATION MISUSE") and
/// hangs that call's task forever — queuing every pending continuation and
/// resuming all of them together in `release()` fixes that. Every caller
/// captured `generation` before the same hide/teardown/reshow event this
/// gate exists to straddle, so they all reach the same discard-or-apply
/// verdict once released; which one a test happens to `await` doesn't
/// change the outcome it observes. That holds for a caller arriving
/// *after* `release()` too, which is why the release can safely be a
/// latch (#0510) rather than a one-shot broadcast.
private actor GatedSampler: SystemMetricsSampling {
    private let result: SystemMetricsSnapshot
    private(set) var callCount = 0
    private var startedContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var hasStarted = false
    /// #0510: `release()` is a latch, not a one-shot broadcast. Resuming
    /// only the continuations parked at that instant left a legal
    /// interleaving that hangs the suite: the periodic tick enters first
    /// and parks, `waitUntilStarted()` returns on *its* arrival, the test
    /// releases it, and the test's own `tickTask` then enters and parks
    /// with nobody left to resume it. `await tickTask.value` has no
    /// timeout, and cancelling a task does not resume a
    /// `withCheckedContinuation`, so the run stops dead instead of
    /// failing. Latching it means a caller arriving after the release
    /// sails straight through.
    private var isReleased = false

    init(result: SystemMetricsSnapshot) {
        self.result = result
    }

    func sampleOnce() async -> SystemMetricsSnapshot {
        callCount += 1
        hasStarted = true
        let waiters = startedContinuations
        startedContinuations.removeAll()
        for waiter in waiters { waiter.resume() }
        guard !isReleased else { return result }
        await withCheckedContinuation { releaseContinuations.append($0) }
        return result
    }

    func waitUntilStarted() async {
        if hasStarted { return }
        await withCheckedContinuation { startedContinuations.append($0) }
    }

    func release() {
        isReleased = true
        let waiters = releaseContinuations
        releaseContinuations.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

@MainActor
private final class FakeSystemMetricsSource: SystemMetricsSource {
    private(set) var startCalls: [(interval: Duration, paused: Bool)] = []
    private(set) var pausedCalls: [Bool] = []
    private(set) var refreshCount = 0
    private(set) var stopCount = 0
    private var onSnapshot: (@MainActor (SystemMetricsSnapshot) -> Void)?

    func start(interval: Duration, paused: Bool, onSnapshot: @escaping @MainActor (SystemMetricsSnapshot) -> Void) {
        startCalls.append((interval, paused))
        self.onSnapshot = onSnapshot
    }

    func setPaused(_ paused: Bool) { pausedCalls.append(paused) }
    func refresh() async { refreshCount += 1 }
    func stop() { stopCount += 1 }

    func deliver(_ snapshot: SystemMetricsSnapshot) { onSnapshot?(snapshot) }
}

private func metricsSnapshot(processes: [ProcessRow] = unorderedProcesses(sample: 1)) -> SystemMetricsSnapshot {
    SystemMetricsSnapshot(
        thermalState: .fair,
        smc: .unavailable,
        cpu: .unavailable,
        memory: .unavailable,
        loadAverage: .zero,
        processes: processes,
        sampledAt: Date()
    )
}

@MainActor
struct SystemMetricsPaneContentTests {

    private func makeContent(
        ledger: SamplerLedger,
        processes: ((Int) -> [ProcessRow])? = nil,
        cores: @escaping (Int) -> Int = { _ in 0 },
        clock: SchedulingClock = TestClock()
    ) -> SystemMetricsPaneContent {
        SystemMetricsPaneContent(source: LocalSystemMetricsSource(
            clock: clock,
            samplerFactory: { FakeSystemMetricsSampler(ledger: ledger, processes: processes, cores: cores) }
        ))
    }

    @Test func tickPublishesProcessesSortedByTheCurrentSort() async {
        let clock = TestClock()
        let content = makeContent(ledger: SamplerLedger(), processes: unorderedProcesses, clock: clock)
        defer { content.tearDown() }
        content.setUp(visible: true)
        #expect(await clock.waitForSleepers(1))
        await content.refreshNow()

        #expect(content.processSort == .default)
        #expect(content.sortedProcesses.map(\.pid) == [10, 20, 30])
    }

    @Test func changingTheSortResortsWithoutSampling() async {
        let ledger = SamplerLedger()
        let clock = TestClock()
        let content = makeContent(ledger: ledger, processes: unorderedProcesses, clock: clock)
        defer { content.tearDown() }
        content.setUp(visible: true)
        #expect(await clock.waitForSleepers(1))
        await content.refreshNow()
        let samples = ledger.sampleCallCount

        content.setProcessSort(ProcessRowSort(field: .name, ascending: true))

        #expect(content.sortedProcesses.map(\.name) == ["alpha", "Bravo", "charlie"])
        #expect(ledger.sampleCallCount == samples)
    }

    @Test func sortIsKeptAcrossTicks() async {
        let clock = TestClock()
        let content = makeContent(ledger: SamplerLedger(), processes: unorderedProcesses, clock: clock)
        defer { content.tearDown() }
        content.setUp(visible: true)
        #expect(await clock.waitForSleepers(1))
        await content.refreshNow()
        content.setProcessSort(ProcessRowSort(field: .name, ascending: true))

        await content.refreshNow()

        #expect(content.processSort == ProcessRowSort(field: .name, ascending: true))
        #expect(content.sortedProcesses.map(\.name) == ["alpha", "Bravo", "charlie"])
        #expect(content.snapshot.processes.map(\.pid) == [30, 10, 20])
    }

    @Test func settingTheSameSortDoesNotNotifyProcessReaders() async {
        let clock = TestClock()
        let content = makeContent(ledger: SamplerLedger(), processes: unorderedProcesses, clock: clock)
        defer { content.tearDown() }
        content.setUp(visible: true)
        #expect(await clock.waitForSleepers(1))
        await content.refreshNow()
        let sort = ProcessRowSort(field: .cpu, ascending: true)
        content.setProcessSort(sort)

        let changed = ProcessSortChangeFlag()
        withObservationTracking {
            _ = content.sortedProcesses
            _ = content.processSort
        } onChange: {
            changed.fired = true
        }
        content.setProcessSort(sort)

        #expect(!changed.fired)
        #expect(content.sortedProcesses.map(\.pid) == [20, 30, 10])
    }

    @Test func sortSurvivesHideAndShow() {
        let content = makeContent(ledger: SamplerLedger(), processes: unorderedProcesses)
        defer { content.tearDown() }
        content.setUp(visible: true)
        let sort = ProcessRowSort(field: .pid, ascending: true)
        content.setProcessSort(sort)

        content.setVisible(false)
        content.setVisible(true)

        #expect(content.processSort == sort)
    }

    @Test func createdHiddenNeverBuildsASamplerOrTicks() async {
        let ledger = SamplerLedger()
        let content = makeContent(ledger: ledger)

        content.setUp(visible: false)
        await content.performTick()

        #expect(content.lifecyclePhase == .suspended)
        #expect(ledger.createCount == 0)
        #expect(ledger.sampleCallCount == 0)
    }

    @Test func createdVisibleBuildsASamplerAndTicks() async {
        let ledger = SamplerLedger()
        let clock = TestClock()
        let content = makeContent(ledger: ledger, clock: clock)
        defer { content.tearDown() }

        content.setUp(visible: true)
        #expect(await clock.waitForSleepers(1))
        #expect(ledger.createCount == 1)
        #expect(ledger.sampleCallCount == 1)
        await content.performTick()

        #expect(content.lifecyclePhase == .active)
        #expect(ledger.sampleCallCount == 2)
    }

    @Test func hidingAnActivePaneStopsTicksImmediately() async {
        let ledger = SamplerLedger()
        let clock = TestClock()
        let content = makeContent(ledger: ledger, clock: clock)
        defer { content.tearDown() }

        content.setUp(visible: true)
        #expect(await clock.waitForSleepers(1))
        await content.performTick()
        content.setVisible(false)
        #expect(clock.pendingCount == 0)
        await content.performTick()
        await content.performTick()
        #expect(await clock.advance(by: SystemMetricsPaneContent.sampleInterval) == 0)

        #expect(content.lifecyclePhase == .suspended)
        // The loop's first tick and one driven tick before the hide; nothing after.
        #expect(ledger.sampleCallCount == 2)
    }

    @Test func showingASuspendedPaneBuildsAFreshSamplerAndRefreshesImmediately() {
        let ledger = SamplerLedger()
        let content = makeContent(ledger: ledger)
        defer { content.tearDown() }

        content.setUp(visible: false)
        content.setVisible(true)

        #expect(content.lifecyclePhase == .active)
        // setUp(visible: false) never built one; setVisible(true) does.
        #expect(ledger.createCount == 1)
    }

    @Test func hideThenShowDiscardsTheOldSamplerAndBuildsAFreshOne() {
        let ledger = SamplerLedger()
        let content = makeContent(ledger: ledger)
        defer { content.tearDown() }

        content.setUp(visible: true)
        content.setVisible(false)
        content.setVisible(true)

        // One sampler for the initial setUp, a second fresh one for the
        // re-show — proving the hidden interval didn't keep the old
        // sampler (and its delta state) alive.
        #expect(ledger.createCount == 2)
    }

    @Test func redundantShowDoesNotRebuildTheSampler() {
        let ledger = SamplerLedger()
        let content = makeContent(ledger: ledger)
        defer { content.tearDown() }

        content.setUp(visible: true)
        content.setVisible(true)
        content.setVisible(true)

        #expect(ledger.createCount == 1)
    }

    @Test func tearDownFromActiveStopsTicksSynchronously() async {
        let ledger = SamplerLedger()
        let content = makeContent(ledger: ledger)

        // No suspension between setUp and tearDown, so the loop task starts
        // already cancelled and never ticks; the zero below depends on it.
        content.setUp(visible: true)
        content.tearDown()
        await content.performTick()

        #expect(content.lifecyclePhase == .tornDown)
        #expect(ledger.sampleCallCount == 0)
    }

    @Test func tearDownIsIdempotent() {
        let ledger = SamplerLedger()
        let content = makeContent(ledger: ledger)

        content.setUp(visible: true)
        content.tearDown()
        content.tearDown()

        #expect(content.lifecyclePhase == .tornDown)
    }

    @Test func refreshNowIsANoOpWhileSuspended() async {
        let ledger = SamplerLedger()
        let content = makeContent(ledger: ledger)

        content.setUp(visible: false)
        await content.refreshNow()

        #expect(ledger.sampleCallCount == 0)
        #expect(content.snapshot == .empty)
    }

    @Test func refreshNowSamplesImmediatelyWhileActive() async {
        let ledger = SamplerLedger()
        let clock = TestClock()
        let content = makeContent(ledger: ledger, clock: clock)
        defer { content.tearDown() }

        content.setUp(visible: true)
        #expect(await clock.waitForSleepers(1))
        await content.refreshNow()

        // One for the loop's first tick, one for the refresh.
        #expect(ledger.sampleCallCount == 2)
    }

    @Test func snapshotStartsEmptyBeforeTheFirstTick() {
        let ledger = SamplerLedger()
        let content = makeContent(ledger: ledger)
        #expect(content.snapshot == .empty)
        #expect(content.lifecyclePhase == .notSetUp)
    }

    /// The sampling loop waits on the injected clock between ticks, so a
    /// test that drives its own ticks sees no wall-clock tick in between.
    @Test func samplingLoopTicksOnlyWhenItsClockAdvances() async {
        let ledger = SamplerLedger()
        let clock = TestClock()
        let content = SystemMetricsPaneContent(source: LocalSystemMetricsSource(
            clock: clock,
            samplerFactory: { FakeSystemMetricsSampler(ledger: ledger) }
        ))
        defer { content.tearDown() }

        content.setUp(visible: true)
        #expect(await clock.waitForSleepers(1))
        #expect(ledger.sampleCallCount == 1)

        #expect(await clock.advance(by: SystemMetricsPaneContent.sampleInterval) == 1)
        #expect(await clock.waitForSleepers(1))
        #expect(ledger.sampleCallCount == 2)
    }

    // MARK: - #0350: off-main-actor sampling

    @Test func sweepRunsOffTheMainActor() async {
        let recorder = ThreadRecordingSampler()
        let content = SystemMetricsPaneContent(source: LocalSystemMetricsSource(
            clock: TestClock(),
            samplerFactory: { recorder }
        ))
        defer { content.tearDown() }

        content.setUp(visible: true)
        await content.performTick()

        let ranOnMainThread = await recorder.ranOnMainThread
        #expect(ranOnMainThread == false)
    }

    @Test func sampleCompletingAfterHideIsDiscarded() async {
        let nonEmptySnapshot = SystemMetricsSnapshot(
            thermalState: .fair,
            smc: .unavailable,
            cpu: .unavailable,
            memory: .unavailable,
            loadAverage: .zero,
            processes: [],
            sampledAt: Date()
        )
        let gated = GatedSampler(result: nonEmptySnapshot)
        let content = SystemMetricsPaneContent(source: LocalSystemMetricsSource(
            clock: TestClock(),
            samplerFactory: { gated }
        ))
        defer { content.tearDown() }

        content.setUp(visible: true)
        let tickTask = Task { await content.performTick() }
        await gated.waitUntilStarted()

        // The sample is now suspended mid-flight, inside sampleOnce().
        // Hiding here must both stop future ticks and make sure *this*
        // in-flight one, once released, doesn't overwrite state.
        content.setVisible(false)
        await gated.release()
        await tickTask.value

        #expect(content.lifecyclePhase == .suspended)
        #expect(content.snapshot == .empty)
    }

    @Test func sampleCompletingAfterTearDownIsDiscarded() async {
        let nonEmptySnapshot = SystemMetricsSnapshot(
            thermalState: .fair,
            smc: .unavailable,
            cpu: .unavailable,
            memory: .unavailable,
            loadAverage: .zero,
            processes: [],
            sampledAt: Date()
        )
        let gated = GatedSampler(result: nonEmptySnapshot)
        let content = SystemMetricsPaneContent(source: LocalSystemMetricsSource(
            clock: TestClock(),
            samplerFactory: { gated }
        ))
        defer { content.tearDown() }

        content.setUp(visible: true)
        let tickTask = Task { await content.performTick() }
        await gated.waitUntilStarted()

        content.tearDown()
        await gated.release()
        await tickTask.value

        #expect(content.lifecyclePhase == .tornDown)
        #expect(content.snapshot == .empty)
    }

    @Test func sampleCompletingAfterHideThenReshowIsDiscardedNotAppliedToTheNewGeneration() async {
        let staleSnapshot = SystemMetricsSnapshot(
            thermalState: .critical,
            smc: .unavailable,
            cpu: .unavailable,
            memory: .unavailable,
            loadAverage: .zero,
            processes: [],
            sampledAt: Date()
        )
        let staleGated = GatedSampler(result: staleSnapshot)
        let freshLedger = SamplerLedger()
        var handedOutStale = false
        let content = SystemMetricsPaneContent(source: LocalSystemMetricsSource(
            clock: TestClock(),
            samplerFactory: {
                if !handedOutStale {
                    handedOutStale = true
                    return staleGated
                }
                return FakeSystemMetricsSampler(ledger: freshLedger)
            }
        ))
        defer { content.tearDown() }

        content.setUp(visible: true)
        let tickTask = Task { await content.performTick() }
        await staleGated.waitUntilStarted()

        // Hide (discards the stale sampler) then show again (builds a
        // fresh one and ticks it) before the stale sampler's in-flight
        // sample is released.
        content.setVisible(false)
        content.setVisible(true)
        await staleGated.release()
        await tickTask.value

        // The stale sampler's result must never land, even though the
        // pane is active again by the time it arrives.
        #expect(content.snapshot != staleSnapshot)
        #expect(content.lifecyclePhase == .active)
    }

    // MARK: - SystemMetricsSource seam

    @Test func setUpVisibleStartsTheSourceUnpausedAtTheSampleInterval() {
        let source = FakeSystemMetricsSource()
        let content = SystemMetricsPaneContent(source: source)
        defer { content.tearDown() }
        content.setUp(visible: true)

        #expect(source.startCalls.count == 1)
        #expect(source.startCalls.first?.paused == false)
        #expect(source.startCalls.first?.interval == SystemMetricsPaneContent.sampleInterval)
    }

    @Test func setUpHiddenStartsTheSourcePaused() {
        let source = FakeSystemMetricsSource()
        let content = SystemMetricsPaneContent(source: source)
        defer { content.tearDown() }
        content.setUp(visible: false)

        #expect(source.startCalls.count == 1)
        #expect(source.startCalls.first?.paused == true)
    }

    @Test func aDeliveredSnapshotIsPublishedInSortOrder() {
        let source = FakeSystemMetricsSource()
        let content = SystemMetricsPaneContent(source: source)
        defer { content.tearDown() }
        content.setUp(visible: true)
        let snapshot = metricsSnapshot()
        source.deliver(snapshot)

        #expect(content.snapshot == snapshot)
        #expect(content.sortedProcesses == ProcessRowSort.default.sorted(snapshot.processes))
    }

    @Test func hidingPausesTheSourceAndShowingResumesIt() {
        let source = FakeSystemMetricsSource()
        let content = SystemMetricsPaneContent(source: source)
        defer { content.tearDown() }
        content.setUp(visible: true)
        content.setVisible(false)
        content.setVisible(true)
        content.setVisible(true)

        #expect(source.pausedCalls == [true, false])
    }

    @Test func aDeliveryWhileSuspendedIsNotPublished() {
        let source = FakeSystemMetricsSource()
        let content = SystemMetricsPaneContent(source: source)
        defer { content.tearDown() }
        content.setUp(visible: true)
        content.setVisible(false)
        source.deliver(metricsSnapshot())

        #expect(content.snapshot == .empty)
    }

    @Test func tearDownStopsTheSourceOnce() {
        let source = FakeSystemMetricsSource()
        let content = SystemMetricsPaneContent(source: source)
        content.setUp(visible: true)
        content.tearDown()
        content.tearDown()
        source.deliver(metricsSnapshot())

        #expect(source.stopCount == 1)
        #expect(content.snapshot == .empty)
    }

    @Test func refreshNowAsksTheSourceOnlyWhileActive() async {
        let source = FakeSystemMetricsSource()
        let content = SystemMetricsPaneContent(source: source)
        defer { content.tearDown() }
        content.setUp(visible: false)
        await content.refreshNow()
        #expect(source.refreshCount == 0)

        content.setVisible(true)
        await content.refreshNow()
        #expect(source.refreshCount == 1)
    }

    @Test func pauseAndResumeWriteNoObservedState() {
        let source = FakeSystemMetricsSource()
        let content = SystemMetricsPaneContent(source: source)
        defer { content.tearDown() }
        content.setUp(visible: true)
        source.deliver(metricsSnapshot())

        let changed = ProcessSortChangeFlag()
        withObservationTracking {
            _ = content.snapshot
            _ = content.sortedProcesses
            _ = content.processSort
        } onChange: {
            changed.fired = true
        }
        content.setVisible(false)
        content.setVisible(true)

        #expect(!changed.fired)
    }

    // MARK: - LocalSystemMetricsSource

    private final class DeliveryCounter {
        var count = 0
    }

    @Test func localSourceStartedPausedBuildsNoSamplerAndDeliversNothing() async {
        let ledger = SamplerLedger()
        let deliveries = DeliveryCounter()
        let source = LocalSystemMetricsSource(clock: TestClock(), samplerFactory: { FakeSystemMetricsSampler(ledger: ledger) })
        defer { source.stop() }
        source.start(interval: .seconds(1), paused: true) { _ in deliveries.count += 1 }
        await source.refresh()

        #expect(ledger.createCount == 0)
        #expect(deliveries.count == 0)
    }

    @Test func localSourceResumesWithAFreshSamplerAndOneDelivery() async {
        let ledger = SamplerLedger()
        let deliveries = DeliveryCounter()
        let clock = TestClock()
        let source = LocalSystemMetricsSource(clock: clock, samplerFactory: { FakeSystemMetricsSampler(ledger: ledger) })
        defer { source.stop() }
        source.start(interval: .seconds(1), paused: false) { _ in deliveries.count += 1 }
        #expect(await clock.waitForSleepers(1))
        #expect(deliveries.count == 1)
        #expect(ledger.createCount == 1)

        source.setPaused(true)
        source.setPaused(false)
        #expect(await clock.waitForSleepers(1))
        #expect(deliveries.count == 2)
        #expect(ledger.createCount == 2)
    }

    @Test func localSourceDeliversOncePerClockTick() async {
        let deliveries = DeliveryCounter()
        let clock = TestClock()
        let source = LocalSystemMetricsSource(clock: clock, samplerFactory: { FakeSystemMetricsSampler(ledger: SamplerLedger()) })
        defer { source.stop() }
        source.start(interval: .seconds(1), paused: false) { _ in deliveries.count += 1 }
        #expect(await clock.waitForSleepers(1))

        #expect(await clock.advance(by: .seconds(1)) == 1)
        #expect(await clock.waitForSleepers(1))
        #expect(deliveries.count == 2)
    }

    @Test func localSourceDropsAnInFlightSampleWhenPaused() async {
        let deliveries = DeliveryCounter()
        let gated = GatedSampler(result: metricsSnapshot())
        let source = LocalSystemMetricsSource(clock: TestClock(), samplerFactory: { gated })
        defer { source.stop() }
        source.start(interval: .seconds(1), paused: false) { _ in deliveries.count += 1 }
        let refreshTask = Task { await source.refresh() }
        await gated.waitUntilStarted()

        source.setPaused(true)
        await gated.release()
        await refreshTask.value

        #expect(deliveries.count == 0)
    }

    @Test func localSourceDeliversNothingAfterStop() async {
        let deliveries = DeliveryCounter()
        let clock = TestClock()
        var createCount = 0
        let gated = GatedSampler(result: metricsSnapshot())
        let source = LocalSystemMetricsSource(clock: clock, samplerFactory: {
            createCount += 1
            return gated
        })
        source.start(interval: .seconds(1), paused: false) { _ in deliveries.count += 1 }
        let refreshTask = Task { await source.refresh() }
        await gated.waitUntilStarted()

        source.stop()
        source.stop()
        await gated.release()
        await refreshTask.value
        source.setPaused(false)

        #expect(deliveries.count == 0)
        #expect(createCount == 1)
    }

    @Test func localSourceStopCancelsAPendingTick() async {
        let deliveries = DeliveryCounter()
        let clock = TestClock()
        let source = LocalSystemMetricsSource(clock: clock, samplerFactory: { FakeSystemMetricsSampler(ledger: SamplerLedger()) })
        source.start(interval: .seconds(1), paused: false) { _ in deliveries.count += 1 }
        #expect(await clock.waitForSleepers(1))
        #expect(clock.pendingCount == 1)
        #expect(deliveries.count == 1)

        source.stop()

        #expect(clock.pendingCount == 0)
        #expect(await clock.advance(by: .seconds(1)) == 0)
        #expect(deliveries.count == 1)
    }

    // MARK: - Remote source

    private func remoteContent(_ data: FakeRemoteData, visible: Bool = true) -> SystemMetricsPaneContent {
        let content = SystemMetricsPaneContent(server: RemoteDataFixtures.server, data: data)
        content.setUp(visible: visible)
        return content
    }

    private func sendSnapshot(_ data: FakeRemoteData, seq: UInt64, sampledAt: Date? = nil) throws {
        var snapshot = RemoteDataFixtures.macSnapshot
        if let sampledAt { snapshot.sampledAt = sampledAt }
        let json = try RemoteDataFixtures.json(snapshot)
        try #require(data.subscription(service: "host")).send(.snapshot(seq: seq, json: json))
    }

    @Test func remoteContentStartsConnectingAndPublishesStatus() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data)
        defer { content.tearDown() }
        #expect(content.server == RemoteDataFixtures.server)
        #expect(content.remoteStatus == .connecting)
        try sendSnapshot(data, seq: 1)
        #expect(content.remoteStatus == .live)
        #expect(content.snapshot == HostSnapshotMapping.snapshot(from: RemoteDataFixtures.macSnapshot))
    }

    @Test func remoteHidingPausesAndShowingResumesWithOneSnapshot() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data)
        defer { content.tearDown() }
        let subscription = try #require(data.subscription(service: "host"))
        try sendSnapshot(data, seq: 1)
        content.setVisible(false)
        #expect(subscription.pausedValues == [true])
        content.setVisible(true)
        #expect(subscription.pausedValues == [true, false])

        let changes = ProcessSortChangeFlag()
        withObservationTracking {
            _ = content.snapshot
        } onChange: {
            changes.fired = true
        }
        let fresh = Date(timeIntervalSince1970: 1_850_000_060)
        try sendSnapshot(data, seq: 2, sampledAt: fresh)
        #expect(changes.fired)
        #expect(content.snapshot.sampledAt == fresh)
        #expect(data.subscribes(service: "host").count == 1)
        #expect(data.subscribes(service: "processes").count == 1)
    }

    @Test func remoteSnapshotArrivingWhileHiddenIsNotPublished() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data, visible: false)
        defer { content.tearDown() }
        #expect(data.subscribes.map(\.paused) == [true, true])
        try sendSnapshot(data, seq: 1)
        #expect(content.snapshot == .empty)
    }

    @Test func remoteStatusWhileHiddenIsStillRecorded() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data)
        defer { content.tearDown() }
        content.setVisible(false)
        let error = RemoteDataFixtures.error(.unreachable)
        try #require(data.subscription(service: "host")).send(.interrupted(error, attempt: 1, retrying: false))
        #expect(content.remoteStatus == .interrupted(error, lastUpdated: nil))
    }

    @Test func remoteTearDownCancelsTheSubscription() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data)
        let subscription = try #require(data.subscription(service: "host"))
        content.tearDown()
        #expect(subscription.cancelCount == 1)
        #expect(content.remoteStatus == .connecting)
    }

    @Test func remoteGateOffNeverShowsThisMacsData() {
        let data = FakeRemoteData(gateOpen: false)
        let content = remoteContent(data)
        defer { content.tearDown() }
        #expect(content.remoteStatus == .gateOff)
        #expect(content.snapshot == .empty)
        #expect(data.subscribes.isEmpty)
    }

    @Test func equalStatusWriteDoesNotNotify() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data)
        defer { content.tearDown() }
        let subscription = try #require(data.subscription(service: "host"))
        subscription.send(.opened(DataOpened(service: "host", version: 1)))
        #expect(content.remoteStatus == .live)
        let changed = ProcessSortChangeFlag()
        withObservationTracking {
            _ = content.remoteStatus
        } onChange: {
            changed.fired = true
        }
        subscription.send(.opened(DataOpened(service: "host", version: 1)))
        #expect(!changed.fired)
    }

    private func sendList(_ data: FakeRemoteData, seq: UInt64 = 1,
                          _ list: ProcessListSnapshot = RemoteDataFixtures.macProcessList) throws {
        try #require(data.subscription(service: "processes")).send(.snapshot(seq: seq, json: try RemoteDataFixtures.json(list)))
    }

    @Test func remoteContentSortsServerRowsWithTheDefaultSort() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data)
        defer { content.tearDown() }
        try sendSnapshot(data, seq: 1)
        try sendList(data)
        #expect(content.remoteProcessList == .listed)
        #expect(content.sortedProcesses.map(\.pid) == [10, 20, 5])
    }

    @Test func remoteSortChangeResortsServerRows() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data)
        defer { content.tearDown() }
        try sendSnapshot(data, seq: 1)
        try sendList(data)
        content.setProcessSort(.init(field: .cpu, ascending: true))
        #expect(content.sortedProcesses.map(\.pid) == [5, 20, 10])
        try sendList(data, seq: 2, RemoteDataFixtures.linuxProcessList)
        #expect(content.sortedProcesses.map(\.pid) == [12, 77, 300])
    }

    @Test func remoteCapKeepsTotalCount() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data)
        defer { content.tearDown() }
        try sendSnapshot(data, seq: 1)
        try sendList(data, RemoteDataFixtures.cappedProcessList(shown: 4_000, total: 5_210))
        #expect(content.snapshot.processes.count == 4_000)
        #expect(content.snapshot.processCount == 5_210)
    }

    @Test func remoteNotPermittedKeepsHostFiguresLive() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data)
        defer { content.tearDown() }
        try sendSnapshot(data, seq: 1)
        try sendList(data)
        try #require(data.subscription(service: "processes")).send(.ended(RemoteDataFixtures.error(.notPermitted)))
        #expect(content.remoteProcessList == .notPermitted)
        #expect(content.remoteStatus == .live)
        #expect(content.sortedProcesses.isEmpty)
        var next = RemoteDataFixtures.macSnapshot
        next.cpu = .init(coreCount: 4, aggregatePercent: 70, perCorePercent: [70, 70, 70, 70])
        try #require(data.subscription(service: "host")).send(.snapshot(seq: 2, json: try RemoteDataFixtures.json(next)))
        #expect(content.snapshot.cpu.aggregatePercent == 70)
    }

    @Test func remoteHidingPausesBothSubscriptions() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data)
        defer { content.tearDown() }
        try sendSnapshot(data, seq: 1)
        content.setVisible(false)
        try sendList(data)
        #expect(content.snapshot.processes.isEmpty)
        content.setVisible(true)
        #expect(try #require(data.subscription(service: "host")).pausedValues == [true, false])
        #expect(try #require(data.subscription(service: "processes")).pausedValues == [true, false])
    }

    @Test func remoteTearDownCancelsBothSubscriptions() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data)
        let host = try #require(data.subscription(service: "host"))
        let processes = try #require(data.subscription(service: "processes"))
        content.tearDown()
        #expect(host.cancelCount == 1)
        #expect(processes.cancelCount == 1)
    }

    @Test func equalProcessListStatusWriteDoesNotNotify() throws {
        let data = FakeRemoteData()
        let content = remoteContent(data)
        defer { content.tearDown() }
        try sendSnapshot(data, seq: 1)
        try sendList(data, seq: 1)
        #expect(content.remoteProcessList == .listed)
        let changed = ProcessSortChangeFlag()
        withObservationTracking {
            _ = content.remoteProcessList
        } onChange: {
            changed.fired = true
        }
        try sendList(data, seq: 2)
        #expect(!changed.fired)
    }

    @Test func twoRemotePanesOpenOneProcessListSubscriptionShape() {
        let data = FakeRemoteData()
        let first = remoteContent(data)
        let second = remoteContent(data)
        defer { first.tearDown(); second.tearDown() }
        let opens = data.subscribes(service: "processes")
        #expect(opens.count == 2)
        #expect(opens[0] == opens[1])
    }

    @Test func localSnapshotProcessCountIsTheRowCount() {
        let row = ProcessRow(pid: 1, name: "a", path: nil, cpuPercent: nil, physFootprintBytes: nil)
        let snapshot = SystemMetricsSnapshot(thermalState: .nominal, smc: .unavailable, cpu: .unavailable,
                                             memory: .unavailable, loadAverage: .zero, processes: [row, row],
                                             sampledAt: nil)
        #expect(snapshot.processTotalCount == nil)
        #expect(snapshot.processCount == 2)
    }

    // MARK: - The top processes and all

    private typealias Busy = BusyProcessesFixture

    /// A visible Pane that has the fixture's processes from its first sample.
    private func busyContent(ledger: SamplerLedger, processes: @escaping (Int) -> [ProcessRow] = { _ in BusyProcessesFixture.rows },
                             cores: @escaping (Int) -> Int = { _ in 0 }) async -> SystemMetricsPaneContent {
        let clock = TestClock()
        let content = makeContent(ledger: ledger, processes: processes, cores: cores, clock: clock)
        content.setUp(visible: true)
        #expect(await clock.waitForSleepers(1))
        return content
    }

    @Test func theListShowsTheTopTenByDefault() async {
        let content = await busyContent(ledger: SamplerLedger())
        defer { content.tearDown() }

        #expect(!content.showsAllProcesses)
        #expect(content.sortedProcesses.map(\.pid) == Busy.topByMemory)
        #expect(content.snapshot.processes == Busy.rows)

        content.setProcessSort(ProcessRowSort(field: .cpu, ascending: false))
        #expect(content.sortedProcesses.map(\.pid) == Busy.topByCPU)
    }

    @Test func showingAllAndTheTopTenAgainTakesNoSample() async {
        let ledger = SamplerLedger()
        let content = await busyContent(ledger: ledger)
        defer { content.tearDown() }
        let samples = ledger.sampleCallCount

        content.setShowsAllProcesses(true)
        #expect(content.sortedProcesses == ProcessRowSort.default.sorted(Busy.rows))
        content.setProcessSort(ProcessRowSort(field: .cpu, ascending: false))
        #expect(content.sortedProcesses.count == Busy.rows.count)
        content.setShowsAllProcesses(false)
        #expect(content.sortedProcesses.map(\.pid) == Busy.topByCPU)
        #expect(ledger.sampleCallCount == samples)
    }

    @Test func theTopTenIsRankedAgainOnEachTick() async {
        let content = await busyContent(ledger: SamplerLedger()) { sample in
            sample == 1 ? Busy.rows : Busy.rows.map { $0.pid == 108 ? Busy.row(108, "alpha", 70, 2_000) : $0 }
        }
        defer { content.tearDown() }
        #expect(content.sortedProcesses.map(\.pid) == Busy.topByMemory)

        await content.refreshNow()

        #expect(content.sortedProcesses.map(\.pid) == [108] + Busy.topByMemory.dropLast())
    }

    @Test func theChoiceSurvivesHideAndShow() async {
        let content = await busyContent(ledger: SamplerLedger())
        defer { content.tearDown() }
        content.setShowsAllProcesses(true)

        content.setVisible(false)
        content.setVisible(true)
        await content.refreshNow()

        #expect(content.showsAllProcesses)
        #expect(content.sortedProcesses.count == Busy.rows.count)
    }

    @Test func settingTheSameChoiceDoesNotNotify() async {
        let content = await busyContent(ledger: SamplerLedger())
        defer { content.tearDown() }
        content.setShowsAllProcesses(true)

        let changed = ProcessSortChangeFlag()
        withObservationTracking {
            _ = content.sortedProcesses
            _ = content.showsAllProcesses
        } onChange: {
            changed.fired = true
        }
        content.setShowsAllProcesses(true)
        #expect(!changed.fired)
        content.setShowsAllProcesses(false)
        #expect(changed.fired)
    }

    private static func hostSnapshot(cores: Int) -> HostSnapshot {
        var snapshot = RemoteDataFixtures.macSnapshot
        snapshot.cpu = .init(coreCount: cores, aggregatePercent: 25, perCorePercent: nil)
        return snapshot
    }

    /// 40 processes; the lower the pid, the more memory.
    private static let manyRows = (1...40).map { Busy.row(pid_t($0), "process", Double($0), UInt64(1_000 - $0)) }

    @Test(arguments: [(12, 18), (11, 17), (4, 10), (0, 10)])
    func theShortListFollowsTheCoresOfTheReading(cores: Int, shown: Int) async {
        let ledger = SamplerLedger()
        let content = await busyContent(ledger: ledger, processes: { _ in Self.manyRows }, cores: { _ in cores })
        defer { content.tearDown() }
        let samples = ledger.sampleCallCount
        #expect(content.sortedProcesses.map(\.pid) == Array(1...pid_t(shown)))

        content.setProcessSort(ProcessRowSort(field: .cpu, ascending: false))
        #expect(content.sortedProcesses.count == shown)
        content.setShowsAllProcesses(true)
        #expect(content.sortedProcesses.count == 40)
        content.setShowsAllProcesses(false)
        #expect(content.sortedProcesses.count == shown)
        #expect(ledger.sampleCallCount == samples)
    }

    @Test func anUnknownCoreCountShortensTheListForThatTickOnly() async {
        let content = await busyContent(ledger: SamplerLedger(), processes: { _ in Self.manyRows }, cores: { $0 == 2 ? 0 : 12 })
        defer { content.tearDown() }
        #expect(content.sortedProcesses.count == 18)
        await content.refreshNow()
        #expect(content.sortedProcesses.count == 10)
        await content.refreshNow()
        #expect(content.sortedProcesses.count == 18)
    }

    @Test func aServersListFollowsTheServersCores() throws {
        let thisMac = ProcessInfo.processInfo.processorCount
        for cores in [thisMac + 8, thisMac + 21] {
            let rows = (1...(3 * cores)).map { Busy.row(pid_t($0), "process", 1, UInt64(100_000 - $0)) }
            let data = FakeRemoteData()
            let content = try serverContent(data, Busy.serverList(rows), cores: cores)
            defer { content.tearDown() }
            #expect(content.sortedProcesses.count == Int((Double(cores) * 1.5).rounded(.up)))
            #expect(data.subscribes(service: "processes").count == 1)
        }
    }

    @Test func readFromTakesTheCoresOfTheMachineItSwitchesTo() async throws {
        let local = await busyContent(ledger: SamplerLedger(), processes: { _ in Self.manyRows }, cores: { _ in 12 })
        let pane = PaneRuntime(kind: .systemMetrics, contentFactory: { _ in local })
        defer { pane.content?.tearDown() }
        func shown() -> (rows: Int?, top: Int?) {
            let content = pane.content as? SystemMetricsPaneContent
            return (content?.sortedProcesses.count, content?.snapshot.cpu.topProcessCount)
        }
        #expect(shown() == (18, 18))

        let remote = try serverContent(FakeRemoteData(), Busy.serverList(Self.manyRows), cores: 20)
        #expect(pane.readFrom(.server(RemoteDataFixtures.server)) { _, _ in remote })
        #expect(shown() == (30, 30))

        let back = await busyContent(ledger: SamplerLedger(), processes: { _ in Self.manyRows }, cores: { _ in 12 })
        #expect(pane.readFrom(.thisMac) { _, _ in back })
        #expect(shown() == (18, 18))
    }

    /// A Pane on a server that sent `list`.
    private func serverContent(_ data: FakeRemoteData, _ list: ProcessListSnapshot, cores: Int = 4) throws -> SystemMetricsPaneContent {
        let content = SystemMetricsPaneContent(server: RemoteDataFixtures.server, data: data)
        content.setUp(visible: true)
        let host = try #require(data.subscription(service: "host"))
        host.send(.opened(DataOpened(service: "host", version: 1)))
        host.send(.snapshot(seq: 1, json: try RemoteDataFixtures.json(Self.hostSnapshot(cores: cores))))
        let processes = try #require(data.subscription(service: "processes"))
        processes.send(.opened(DataOpened(service: "processes", version: 1)))
        processes.send(.snapshot(seq: 1, json: try RemoteDataFixtures.json(list)))
        return content
    }

    @Test func aServersListIsTrimmedInBatty() throws {
        let data = FakeRemoteData()
        let content = try serverContent(data, Busy.serverList())
        defer { content.tearDown() }

        #expect(content.sortedProcesses.map(\.pid) == Busy.topByMemory)
        #expect(content.snapshot.processes.count == Busy.rows.count)
        let open = try #require(data.subscribes(service: "processes").first?.open)
        #expect(try open.params?.decode(ProcessListParams.self) == ProcessListParams(interval: 1))

        let subscribes = data.subscribes.count
        content.setShowsAllProcesses(true)
        #expect(content.sortedProcesses.count == Busy.rows.count)
        content.setProcessSort(ProcessRowSort(field: .cpu, ascending: false))
        content.setShowsAllProcesses(false)
        #expect(content.sortedProcesses.map(\.pid) == Busy.topByCPU)
        #expect(data.subscribes.count == subscribes)
    }

    @Test func aCappedServerListRanksWhatWasSent() throws {
        let filler = (1_000..<(5_000 - Busy.rows.count)).map { Busy.row(pid_t($0), "filler", 0, 1) }
        let content = try serverContent(FakeRemoteData(), Busy.serverList(filler + Busy.rows, totalCount: 5_210))
        defer { content.tearDown() }

        #expect(content.sortedProcesses.map(\.pid) == Busy.topByMemory)
        #expect(content.snapshot.processes.count == 4_000)
        #expect(content.snapshot.processCount == 5_210)
    }
}
