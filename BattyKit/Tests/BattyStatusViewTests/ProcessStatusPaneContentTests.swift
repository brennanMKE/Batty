// ProcessStatusPaneContentTests.swift

@testable import BattyHostTestSupport
import BelfryProtocol
import Foundation
import Testing
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyKitTestSupport

/// Covers `ProcessStatusPaneContent` (`#0305`) — the `PaneContentLifecycle`
/// conformer that samples another same-uid process's status. Exercises
/// real `ProcessInspector` calls against real processes (this test
/// executor itself, `launchd`, and short-lived spawned children), the same
/// live-process methodology `docs/design/process-status-view.md`'s own
/// spike used, rather than a mock — the whole point of this view is what
/// the *real* kernel will and won't hand back.
///
/// `.serialized` (review round 2, B3) — see `GitStatusPaneContentTests`'s
/// matching doc comment for what this is (and is not) protecting against.
/// Its tests await their children's exits off the main actor, so it now only
/// orders the suite's own sampling tests against each other.
@Suite(.serialized)
@MainActor
struct ProcessStatusPaneContentTests {

    // MARK: - Default sampling cadence (review round 2, N3)

    /// Every other test in this file injects a short `samplingInterval` so
    /// it never has to pay production's real 1s cadence in wall clock —
    /// which means nothing else here would notice a regression to that
    /// default. Pin it directly, instantly, on a default-initialized
    /// instance instead.
    @Test func defaultSamplingIntervalMatchesProductionDesign() {
        let content = ProcessStatusPaneContent(target: nil, tabLookup: { _ in nil })
        #expect(content.samplingIntervalForTesting == .seconds(1))
    }

    // MARK: - No selection

    @Test func noTargetStartsAndStaysNoSelection() {
        let content = ProcessStatusPaneContent(target: nil, tabLookup: { _ in nil })
        #expect(content.hasNoSelection)
        content.setUp(visible: true)
        #expect(content.hasNoSelection)
        #expect(content.lifecyclePhase == .active)
        #expect(content.snapshot == nil)
    }

    // MARK: - Pinned mode: setUp/setVisible/tearDown transitions

    @Test func setUpVisibleSamplesImmediatelyForAPinnedTarget() {
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil })
        content.setUp(visible: true)
        #expect(content.lifecyclePhase == .active)
        #expect(content.hasNoSelection == false)
        #expect(content.snapshot?.pid == getpid())
        #expect(content.runState == .running)
    }

    /// `docs/pane-view-lifecycle.md` §4: "setup must not create work it
    /// would immediately have to suspend" — created hidden goes straight
    /// to `.suspended` and performs no sample.
    @Test func setUpHiddenNeverSamples() {
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil })
        content.setUp(visible: false)
        #expect(content.lifecyclePhase == .suspended)
        #expect(content.snapshot == nil)
    }

    @Test func showingASuspendedPaneSamplesImmediately() {
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil })
        content.setUp(visible: false)
        content.setVisible(true)
        #expect(content.lifecyclePhase == .active)
        #expect(content.snapshot?.pid == getpid())
    }

    @Test func tearDownIsIdempotentAndTerminal() {
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil })
        content.setUp(visible: true)
        content.tearDown()
        #expect(content.lifecyclePhase == .tornDown)
        content.tearDown()
        #expect(content.lifecyclePhase == .tornDown)
        // A rejected event after teardown must not reactivate sampling.
        content.setVisible(true)
        #expect(content.lifecyclePhase == .tornDown)
    }

    /// The real evidence #0289's lesson demands: sampling actually stops
    /// after hide, and actually resumes after show. `#0431`: driven through
    /// an injected `TestClock` (`#0428`) instead of a real wall-clock
    /// cadence — `advance(by:)` fires the periodic sampler's due tick, and
    /// `waitForSleepers(1)` afterward is the real "this tick's
    /// `performSample()` already ran and the loop is back asleep" signal
    /// (`docs/async-test-seams.md` §1's "once per tick" pattern), not a
    /// guess at scheduling order or a fixed sleep. The injected 20ms
    /// interval (non-default; production is 1s) only has to be small
    /// enough that "50 more intervals" below is a cheap virtual-time
    /// advance — it costs no real wall clock either way.
    @Test func samplingStopsWhileSuspendedAndResumesWhenShown() async throws {
        let clock = TestClock()
        let content = ProcessStatusPaneContent(
            target: .pinned(getpid()),
            tabLookup: { _ in nil },
            samplingInterval: .milliseconds(20),
            clock: clock
        )
        // #0431 round 2, B3: without this, an early `return` from either
        // `waitForSleepers` guard below (or just reaching the end of the
        // test with sampling resumed) leaves a `Task` parked on `clock`
        // forever — `TestClock` never lets time pass on its own, so
        // nothing else would ever wake or cancel it.
        defer { content.tearDown() }
        content.setUp(visible: true)
        let firstCapture = try #require(content.lastSampleAt)

        guard await clock.waitForSleepers(1) else {
            Issue.record("waitForSleepers(1) never reached its threshold before the first tick")
            return
        }
        await clock.advance(by: .milliseconds(20))
        guard await clock.waitForSleepers(1) else {
            Issue.record("waitForSleepers(1) never reached its threshold after the first tick")
            return
        }
        let secondCapture = try #require(content.lastSampleAt)
        #expect(secondCapture > firstCapture)

        content.setVisible(false)
        // Hiding cancels the pending sleep synchronously — `TestClock
        // .sleep(for:)` wraps its continuation in
        // `withTaskCancellationHandler`, so the sleeper is removed and
        // resumed as part of this same `Task.cancel()` call, before
        // `setVisible` even returns (`docs/async-test-seams.md` §1).
        #expect(clock.pendingCount == 0, "hiding must cancel the pending sleep synchronously, not just eventually")
        let capturedAtHideTime = content.lastSampleAt

        // Advance many sampling intervals while hidden (review round 2,
        // B5's "nothing sampled while hidden" guarantee — comment
        // preserved from the pre-#0431 version: this is not merely
        // proving `.cancel()` was called; the periodic loop's own
        // `guard lifecyclePhase == .active` would already stop a *leaked*
        // Task on its next tick regardless of cancellation, and mutation
        // M5 removes both guards together). Unlike a fixed wall-clock
        // window, this can't miss a leaked loop: every loop goes through
        // this same scheduler, so a leaked `Task` would still be parked on
        // `clock.sleep(for:)` and this advance would fire it.
        _ = await clock.advance(by: .milliseconds(20 * 50))
        #expect(content.lastSampleAt == capturedAtHideTime)
        #expect(clock.pendingCount == 0, "advancing while hidden must not schedule anything new")

        content.setVisible(true)
        // The resume-and-refresh sample runs synchronously inside
        // `setVisible` itself (`startSampling` calls `performSample()`
        // before scheduling the next tick) — no wait needed.
        let resumedCapture = try #require(content.lastSampleAt)
        #expect(resumedCapture > capturedAtHideTime!)
    }

    // MARK: - Permission-denied state (§3.5)

    @Test func permissionDeniedShowsPathAndBasenameFallbackButNoMetricsOrCommandLine() {
        let content = ProcessStatusPaneContent(target: .pinned(1), tabLookup: { _ in nil }) // launchd
        content.setUp(visible: true)
        #expect(content.runState == .permissionDenied)
        #expect(content.snapshot?.executablePath != nil)
        #expect(content.snapshot?.name == "launchd")
        #expect(content.snapshot?.commandLine == nil)
        #expect(content.snapshot?.cpuPercent == nil)
    }

    // MARK: - Idle ticks do not notify (#0614)

    private func notifies<Value>(
        _ content: ProcessStatusPaneContent,
        read: @escaping (ProcessStatusPaneContent) -> Value,
        write: () -> Void
    ) -> Bool {
        let flag = ProcessStatusChangeFlag()
        withObservationTracking { _ = read(content) } onChange: { flag.fired = true }
        write()
        return flag.fired
    }

    private static let fixedMetrics = ProcessInspector.CoreMetrics(
        residentBytes: 4096,
        physFootprintBytes: 8192,
        threadCount: 3,
        openFileCount: 5,
        cpuTicksUser: 100,
        cpuTicksSystem: 50
    )

    @Test func idleTickDoesNotNotifySnapshotReaders() throws {
        let content = ProcessStatusPaneContent(
            target: .pinned(getpid()),
            tabLookup: { _ in nil },
            coreMetricsProvider: { _ in .success(Self.fixedMetrics) },
            clock: TestClock()
        )
        content.sampleNowForTesting()
        content.sampleNowForTesting()
        let snapshot = try #require(content.snapshot)
        #expect(snapshot.threadCount == 3)

        let fired = notifies(content, read: { ($0.snapshot, $0.runState, $0.hasNoSelection, $0.lastSeenAt) }) {
            content.sampleNowForTesting()
        }
        #expect(!fired, "an idle tick with identical metrics must not notify the view")
    }

    @Test func permissionDeniedTickDoesNotNotifyWhenIdentityUnchanged() {
        let content = ProcessStatusPaneContent(target: .pinned(1), tabLookup: { _ in nil }) // launchd
        content.sampleNowForTesting()
        content.sampleNowForTesting()
        #expect(content.runState == .permissionDenied)

        let fired = notifies(content, read: { ($0.snapshot, $0.runState) }) {
            content.sampleNowForTesting()
        }
        #expect(!fired, "an unchanged permission-denied target must not notify every tick")
    }

    @Test func exitedBannerStillShowsLastSampleTime() async {
        let sampleTime = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(now: sampleTime)
        let processGone = FailureSwitch()
        let content = ProcessStatusPaneContent(
            target: .pinned(getpid()),
            tabLookup: { _ in nil },
            coreMetricsProvider: { _ in processGone.on ? .failure(.processNotFound) : .success(Self.fixedMetrics) },
            clock: clock
        )
        content.sampleNowForTesting()
        #expect(content.runState == .running)
        #expect(content.lastSeenAt == nil)

        _ = await clock.advance(by: .seconds(5))
        processGone.on = true
        content.sampleNowForTesting()

        #expect(content.runState == .exited)
        #expect(content.lastSeenAt == sampleTime)
    }

    @Test func repeatedUnavailableTicksDoNotRenotifyLastSeenReaders() async {
        let sampleTime = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(now: sampleTime)
        let shouldFail = FailureSwitch()
        let content = ProcessStatusPaneContent(
            target: .pinned(getpid()),
            tabLookup: { _ in nil },
            coreMetricsProvider: { _ in shouldFail.on ? .failure(.unexpected(errno: 99)) : .success(Self.fixedMetrics) },
            clock: clock
        )
        content.sampleNowForTesting()
        _ = await clock.advance(by: .seconds(5))
        shouldFail.on = true
        content.sampleNowForTesting()
        #expect(content.runState == .unavailable)
        #expect(content.lastSeenAt == sampleTime)

        let fired = notifies(content, read: { ($0.snapshot, $0.runState, $0.lastSeenAt) }) {
            content.sampleNowForTesting()
        }
        #expect(!fired, "a repeated unavailable tick must not notify the banner")
        #expect(content.lastSeenAt == sampleTime)
    }

    @Test func retargetClearsLastSeenAt() {
        let shouldFail = FailureSwitch()
        let content = ProcessStatusPaneContent(
            target: .pinned(getpid()),
            tabLookup: { _ in nil },
            coreMetricsProvider: { _ in shouldFail.on ? .failure(.unexpected(errno: 99)) : .success(Self.fixedMetrics) },
            clock: TestClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        )
        content.sampleNowForTesting()
        shouldFail.on = true
        content.sampleNowForTesting()
        #expect(content.lastSeenAt != nil)

        content.retarget(to: .pinned(getpid()))
        #expect(content.lastSeenAt == nil)
        #expect(content.lastSampleAt == nil)
    }

    // MARK: - Unavailable state on an unexpected errno (#0356)

    /// #0356's core regression: `.failure(.unexpected(errno:))` used to be
    /// log-only, leaving `runState` at whatever it was before (`.running`
    /// on a pane that had already sampled successfully at least once) —
    /// the chip kept claiming "Running" over a snapshot that had stopped
    /// updating. There is no live process this codebase has ever observed
    /// producing a real `.unexpected` errno (every real failure is
    /// `ESRCH`/`EPERM`), so this drives it through the injected
    /// `coreMetricsProvider` seam rather than hunting for one.
    @Test func unexpectedSampleFailureFlipsToUnavailableAndKeepsTheLastKnownSnapshot() {
        let shouldFail = FailureSwitch()
        let content = ProcessStatusPaneContent(
            target: .pinned(getpid()),
            tabLookup: { _ in nil },
            coreMetricsProvider: { pid in
                shouldFail.on ? .failure(.unexpected(errno: 99)) : ProcessInspector.coreMetrics(pid: pid)
            }
        )
        content.setUp(visible: true)
        #expect(content.runState == .running)
        let lastGoodSnapshot = content.snapshot
        #expect(lastGoodSnapshot != nil)

        shouldFail.on = true
        content.sampleNowForTesting()

        #expect(content.runState == .unavailable)
        // The last successful sample is kept, not cleared — "what it was,"
        // matching `.exited`'s own tombstone shape (`.permissionDenied` is
        // different: it replaces `snapshot` with a fresh identity-only one
        // rather than keeping the prior one — see that branch's own test).
        #expect(content.snapshot == lastGoodSnapshot)
    }

    /// S1: `.unexpected` must reset the CPU baseline (`cpuTracker.reset()`)
    /// so a later recovery doesn't delta the recovery sample's CPU ticks
    /// against a baseline taken before the gap — deleting that
    /// `cpuTracker.reset()` call passes every other test in this file, so
    /// this drives the reset through observable behavior directly: the
    /// first sample after recovering has no prior baseline, exactly like
    /// the very first sample of a fresh `ProcessStatusPaneContent`.
    @Test func unavailableResetsTheCPUBaselineSoRecoveryHasNoStaleDelta() {
        let shouldFail = FailureSwitch()
        let content = ProcessStatusPaneContent(
            target: .pinned(getpid()),
            tabLookup: { _ in nil },
            coreMetricsProvider: { pid in
                shouldFail.on ? .failure(.unexpected(errno: 99)) : ProcessInspector.coreMetrics(pid: pid)
            }
        )
        content.setUp(visible: true)
        #expect(content.snapshot?.cpuPercent == nil, "no prior baseline yet on the very first sample")

        shouldFail.on = true
        content.sampleNowForTesting()
        #expect(content.runState == .unavailable)

        shouldFail.on = false
        content.sampleNowForTesting()

        #expect(content.runState == .running)
        #expect(content.snapshot?.cpuPercent == nil, "cpuTracker.reset() in the .unexpected branch means the recovery sample has no prior baseline either — without it, this would delta against the pre-failure baseline instead")
    }

    /// A transient errno must self-heal: the periodic sampling `Task` is
    /// never cancelled on `.unexpected` (unlike `.processNotFound`), so a
    /// later successful sample flips `runState` straight back to
    /// `.running` with a fresh snapshot — no distinct "recovery" action
    /// needed.
    @Test func unavailableRecoversToRunningOnTheNextSuccessfulSample() {
        let shouldFail = FailureSwitch()
        shouldFail.on = true
        let content = ProcessStatusPaneContent(
            target: .pinned(getpid()),
            tabLookup: { _ in nil },
            coreMetricsProvider: { pid in
                shouldFail.on ? .failure(.unexpected(errno: 99)) : ProcessInspector.coreMetrics(pid: pid)
            }
        )
        content.setUp(visible: true)
        #expect(content.runState == .unavailable)
        #expect(content.snapshot == nil, "never sampled successfully yet — nothing to have shown before the failure")

        shouldFail.on = false
        content.sampleNowForTesting()

        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == getpid())
    }

    /// The periodic sampling `Task` must still be alive after an
    /// `.unexpected` failure — the design decision this issue makes is
    /// retry (not tombstone): sampling keeps ticking so a persistent
    /// failure keeps showing `.unavailable` freshly rather than freezing,
    /// and a transient one can recover on its own.
    @Test func unavailableDoesNotCancelThePeriodicSamplingTask() {
        let content = ProcessStatusPaneContent(
            target: .pinned(getpid()),
            tabLookup: { _ in nil },
            coreMetricsProvider: { _ in .failure(.unexpected(errno: 99)) }
        )
        content.setUp(visible: true)
        #expect(content.runState == .unavailable)
        #expect(content.isSamplingTaskAlive, "an unexpected errno must keep retrying, unlike a confirmed .processNotFound exit")
    }

    // MARK: - Exited / tombstone state (§3.6), pinned mode

    @Test func pinnedTargetTombstonesOnExitAndStopsSampling() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["0.05"]
        let exited = ChildProcessFixture.exitEvent(of: process)
        try process.run()
        let pid = process.processIdentifier
        guard await exited() else { Issue.record("sleep 0.05 never exited"); return }

        let content = ProcessStatusPaneContent(target: .pinned(pid), tabLookup: { _ in nil })
        content.setUp(visible: true)
        guard case .exited = content.runState else {
            Issue.record("expected .exited, got \(content.runState)")
            return
        }

        // Once tombstoned, hide/show must not resurrect sampling.
        content.setVisible(false)
        content.setVisible(true)
        guard case .exited = content.runState else {
            Issue.record("expected .exited to stick, got \(content.runState)")
            return
        }
    }

    // MARK: - Mode B: following a Tab

    @Test func followingATabWithNoForegroundPidIsNoSelectionNotTombstone() {
        let tab = TabRuntime()
        let content = ProcessStatusPaneContent(target: .followingTab(tab.id), tabLookup: { id in
            id == tab.id ? tab : nil
        })
        content.setUp(visible: true)
        // `terminalNSView` is nil in this headless test — no AppKit surface
        // was ever attached — so `foregroundPid` is nil: "no selection,"
        // not "the tab is gone."
        #expect(content.hasNoSelection)
        guard case .running = content.runState else {
            Issue.record("expected .running (no-selection doesn't touch runState), got \(content.runState)")
            return
        }
    }

    @Test func followingATabTombstonesWhenTheTabLookupMisses() {
        let missingTabID = UUID()
        let content = ProcessStatusPaneContent(target: .followingTab(missingTabID), tabLookup: { _ in nil })
        content.setUp(visible: true)
        guard case .exited = content.runState else {
            Issue.record("expected .exited, got \(content.runState)")
            return
        }
        #expect(content.hasNoSelection == false)
    }

    // MARK: - Retargeting (§2's "Choose Process…")

    @Test func retargetResetsStateAndSamplesTheNewTargetImmediatelyWhileActive() {
        let content = ProcessStatusPaneContent(target: nil, tabLookup: { _ in nil })
        content.setUp(visible: true)
        #expect(content.hasNoSelection)

        content.retarget(to: .pinned(getpid()))
        #expect(content.hasNoSelection == false)
        #expect(content.snapshot?.pid == getpid())
        #expect(content.lifecyclePhase == .active)
    }

    @Test func retargetWhileSuspendedDoesNotSampleUntilShown() {
        let content = ProcessStatusPaneContent(target: nil, tabLookup: { _ in nil })
        content.setUp(visible: false)
        content.retarget(to: .pinned(getpid()))
        #expect(content.lifecyclePhase == .suspended)
        #expect(content.snapshot == nil)
    }

    /// A child as the Child Processes list would show `pid` now.
    private static func child(of pid: pid_t) -> ProcessInspector.ChildProcess? {
        ProcessInspector.listedIdentity(pid: pid).map {
            ProcessInspector.ChildProcess(id: pid, name: $0.name, startSeconds: $0.startSeconds, startMicroseconds: $0.startMicroseconds)
        }
    }

    @Test func watchInsteadPinsToTheGivenChildPid() throws {
        let content = ProcessStatusPaneContent(target: .pinned(1), tabLookup: { _ in nil })
        content.setUp(visible: true)
        #expect(content.runState == .permissionDenied)

        content.watchInstead(child: try #require(Self.child(of: getpid())))
        #expect(content.target == .pinned(getpid()))
        #expect(content.snapshot?.pid == getpid())
        #expect(content.runState == .running)
    }

    // MARK: - CPU% correctness (review round 1, B1) — a real value, not
    // just "some Optional got set"

    /// The direct regression test for B1: `ri_user_time`/`ri_system_time`
    /// are mach-absolute-time ticks, not nanoseconds, and treating them as
    /// nanoseconds under-reported CPU% by ~42x (2.4% measured vs. the
    /// correct ~99.97% for a process pegging one core). This burns real
    /// CPU between two samples and asserts the *value*, not merely that
    /// `cpuPercent` is non-nil — a test that only checked "is a Double
    /// present" is exactly the shape of test that let B1 ship in round 1.
    ///
    /// Review round 2, B4: a fixed floor on `cpuPercent` (originally
    /// `> 10`) is a claim about how much of a *shared* core this process
    /// got — a quantity a sufficiently loaded machine can legitimately
    /// drive below any fixed floor without `ProcessCPUDeltaTracker` being
    /// wrong at all (measured 9.55%/8.56% under ~30-process contention
    /// during that review, both genuine, both below the old floor). This
    /// version instead recomputes the expected percentage from the same
    /// raw kernel ticks production itself saw, and checks production's
    /// answer against *that*, not against a magnitude assumption about the
    /// host machine. A B1-class ~42x scaling bug fails this at any
    /// contention level; a merely-busy shared machine does not.
    ///
    /// `#0431`: rewritten to remove every wall-clock dependency the
    /// original had. The workload is a *fixed amount of work* (a constant
    /// iteration count), not a `while Date() < deadline` time span, and the
    /// interval the percentage is computed over is an explicit
    /// `TestClock.advance(by:)` amount rather than a `Date()` bracket —
    /// feeding `ProcessCPUDeltaTracker` its `at:` timestamps from the
    /// injected clock (`#0428`).
    ///
    /// #0431 round 2, B2: an earlier version of this rewrite called
    /// ``cpuPercent(for:)`` directly with hand-built `ProcessSample`s,
    /// bypassing `sample(pid:)` entirely — which let two real mutations
    /// pass: `cpuPercent` hardcoded to `nil` in `sample(pid:)`'s `.success`
    /// branch, and `cpuTicksUser` dropped when that branch builds its
    /// `ProcessSample`. Neither mutation sits on the path a direct
    /// `cpuPercent(for:)` call exercises. This version goes through the
    /// real path instead — `setUp`/`sampleNowForTesting`, which call
    /// `sample(pid:)`, which calls `cpuPercent(for:)` internally — with a
    /// recording `coreMetricsProvider` that still calls the real
    /// `ProcessInspector.coreMetrics` but records each result. So this test
    /// pins production's own tracker math and clock wiring against the
    /// exact ticks `sample(pid:)` itself read, rather than an independent
    /// second `ProcessInspector.coreMetrics` call of its own (which is what
    /// let the two mutations above hide: a *second*, separate read can't
    /// see what production's own call returned).
    ///
    /// `samplingInterval` is set far longer than the 1-second `advance(by:)`
    /// below, deliberately: production's own periodic sampling `Task` is
    /// also parked on this same `TestClock`, and if its interval matched
    /// the advance exactly, that advance would fire *two* samples (the
    /// periodic tick and this test's own `sampleNowForTesting()`) in an
    /// order this test doesn't control, corrupting which two recorded
    /// metrics are "before" and "after" the burn.
    @Test func cpuPercentReflectsSubstantialRealCoreUsage() async throws {
        let clock = TestClock()
        var recordedMetrics: [ProcessInspector.CoreMetrics] = []
        let content = ProcessStatusPaneContent(
            target: .pinned(getpid()),
            tabLookup: { _ in nil },
            samplingInterval: .seconds(60),
            coreMetricsProvider: { pid in
                let result = ProcessInspector.coreMetrics(pid: pid)
                if case .success(let metrics) = result {
                    recordedMetrics.append(metrics)
                }
                return result
            },
            clock: clock
        )
        defer { content.tearDown() }
        content.setUp(visible: true) // establishes the CPU baseline; cpuPercent is nil on this first sample
        #expect(content.snapshot?.cpuPercent == nil, "no prior baseline yet on the very first sample")

        // Burn a fixed amount of real CPU — a constant iteration count,
        // not a time span (#0431), and cheap per-iteration arithmetic
        // rather than `Double.random` (#0431 round 2) — on a *detached*
        // task, off this package's MainActor: this suite runs alongside
        // ~1100 other tests, several of which are themselves
        // MainActor-isolated, and MainActor is one serial queue, so a
        // tight synchronous loop running *on* it would starve every other
        // MainActor-isolated test in the same parallel batch for its whole
        // duration (observed directly when an earlier version of this test
        // spun inline). The CPU time still accrues to this same process
        // (`getpid()`) regardless of which thread burns it, so the
        // measurement is unaffected.
        await Task.detached(priority: .userInitiated) {
            var sink: Double = 0
            for i in 0..<1_000_000 {
                sink += Foundation.sqrt(Double(i % 97) + 1)
            }
            _ = sink
        }.value

        // An arbitrary but explicit interval — not measured from wall
        // clock — that both production's own tracker and this test's
        // recomputation divide by.
        _ = await clock.advance(by: .seconds(1))
        content.sampleNowForTesting()

        let cpuPercent = try #require(content.snapshot?.cpuPercent)

        guard recordedMetrics.count >= 2 else {
            Issue.record("expected at least 2 recorded coreMetrics calls (baseline + post-burn sample), got \(recordedMetrics.count)")
            return
        }
        let before = recordedMetrics[recordedMetrics.count - 2]
        let after = recordedMetrics[recordedMetrics.count - 1]
        let deltaTicks = (after.cpuTicksUser &+ after.cpuTicksSystem)
            &- (before.cpuTicksUser &+ before.cpuTicksSystem)
        try #require(deltaTicks > 0, "the fixed CPU burn above must have produced measurable ticks")

        let deltaSeconds = Double(deltaTicks) * MachTimebase.nanosecondsPerTick / 1_000_000_000
        let expectedPercent = deltaSeconds * 100 // interval == 1 second

        // A tight tolerance, not the old 5x band — both sides now share
        // the exact same recorded ticks and the exact same interval, so
        // the only remaining slack is floating-point rounding, not
        // scheduling or bracketing skew. A B1-class ~42x scaling bug fails
        // this by orders of magnitude either way.
        #expect(
            abs(cpuPercent - expectedPercent) < 0.001,
            "production cpuPercent (\(cpuPercent)) diverges from the recomputed expectation (\(expectedPercent)) from the same recorded ticks over the same interval — looks like a B1-class ticks-as-nanoseconds regression"
        )
    }

    // MARK: - Cross-pid CPU delta (review round 1, B2)

    /// `#0314` merge: the pid-keyed CPU-delta baseline now lives in the
    /// shared `ProcessCPUDeltaTracker` (fed one `ProcessSample` per tick
    /// via `ProcessStatusPaneContent.cpuPercent(for:)`), not a hand-rolled
    /// dictionary — this pins the same B2 property (a pid change resets
    /// the baseline rather than delta-ing across two different
    /// processes' CPU totals) through that real integration point,
    /// tested directly rather than only through mode B (which needs a
    /// live AppKit `foregroundPid` this headless target can't produce).
    @Test func cpuPercentResetsTheBaselineWhenThePidChanges() {
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil })

        func sample(pid: pid_t, ticksUser: UInt64) -> ProcessSample {
            ProcessSample(
                pid: pid,
                name: "test",
                path: nil,
                threadCount: 1,
                physFootprintBytes: 0,
                residentSizeBytes: 0,
                cpuTicksUser: ticksUser,
                cpuTicksSystem: 0
            )
        }

        let first = content.cpuPercent(for: sample(pid: getpid(), ticksUser: 1_000_000))
        #expect(first == nil, "no prior baseline yet")

        let second = content.cpuPercent(for: sample(pid: getpid(), ticksUser: 1_500_000))
        #expect(second != nil, "same pid, later sample — should delta normally")

        // A different pid's next sample must not delta against the first
        // pid's accumulated total, no matter how large a jump that would
        // imply — B2's cross-pid bug.
        let otherPid = getpid() &+ 1
        let crossPid = content.cpuPercent(for: sample(pid: otherPid, ticksUser: 999_999_999))
        #expect(crossPid == nil, "a pid change must reset the baseline, not compute a delta across two different processes' CPU totals")
    }

    // MARK: - Tombstone does not resample a second time (review round 1, B4)

    /// The empirical bug review round 1 found: `startSampling()` guarded
    /// `runState` *before* the immediate `performSample()` call but not
    /// after, so a target that tombstones on its very first sample still
    /// went on to schedule the periodic `Task` — which woke up ~1s later,
    /// re-detected the same exit, and silently overwrote the first (and
    /// only correct) detection. Checked structurally
    /// (`isSamplingTaskAlive`), not just by re-reading `runState` after a
    /// wait, so a regression is caught even if a future change makes the
    /// second detection idempotent in some other way.
    @Test func tombstoningOnTheImmediateSampleNeverSchedulesThePeriodicTask() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["0.05"]
        let exited = ChildProcessFixture.exitEvent(of: process)
        try process.run()
        let pid = process.processIdentifier
        guard await exited() else { Issue.record("sleep 0.05 never exited"); return }

        let content = ProcessStatusPaneContent(target: .pinned(pid), tabLookup: { _ in nil })
        content.setUp(visible: true)
        guard case .exited = content.runState else {
            Issue.record("expected .exited, got \(content.runState)")
            return
        }
        #expect(content.snapshot == nil, "never sampled successfully — nothing to have shown before the exit")
        #expect(content.isSamplingTaskAlive == false, "B4: the periodic Task must never be scheduled after the immediate sample already tombstoned")
    }

    // MARK: - `.exited` shows the last successful sample's time, not the
    // detection time (review round 1, B5)

    @Test func exitedStateShowsTheLastSuccessfulSampleTimeNotTheDetectionTime() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/cat")
        ChildLifetime.hold(process)
        try process.run()
        defer { await ChildProcessFixture.killAndAwaitExit(process) }
        let pid = process.processIdentifier

        let content = ProcessStatusPaneContent(target: .pinned(pid), tabLookup: { _ in nil })
        content.setUp(visible: true) // the process is still alive here
        guard case .running = content.runState else {
            Issue.record("precondition failed: expected .running before the process exits")
            return
        }
        let lastGoodCapture = try #require(content.lastSampleAt)

        await ChildProcessFixture.killAndAwaitExit(process)
        content.sampleNowForTesting()

        guard case .exited = content.runState else {
            Issue.record("expected .exited, got \(content.runState)")
            return
        }
        // B5: must be the time of the last successful sample (captured
        // while the process was still alive), never a fresh `Date()`
        // stamped at the moment the exit was merely detected.
        #expect(content.lastSeenAt == lastGoodCapture)
    }

    // MARK: - The sampling Task reference is actually released, not just
    // "phase says so" (review round 1's general test-gap finding)

    /// Named for what this actually checks (review round 3, N2 — the
    /// original name, "...ActuallyCancels...", claimed more than the
    /// assertion below can back up): `isSamplingTaskAlive == false` proves
    /// the `samplingTask` reference was released, which is exactly what
    /// catches "hide forgot to call `stopSampling()` at all" (the original
    /// round 1 regression this test exists for) — but it is silent on
    /// whether the `Task` was actually `.cancel()`-ed before that
    /// reference was dropped. Mutation-tested (M6) and confirmed: dropping
    /// `.cancel()` from `stopSampling()` while still nil-ing the reference
    /// passes this test, because the periodic loop's own
    /// `lifecyclePhase == .active` guard independently stops it from
    /// sampling again regardless. That gap is real, disclosed, and not
    /// what this test claims to cover.
    @Test func hidingReleasesTheSamplingTaskReferenceNotJustTheObservablePhase() {
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil })
        content.setUp(visible: true)
        #expect(content.isSamplingTaskAlive)

        content.setVisible(false)
        #expect(content.isSamplingTaskAlive == false, "review round 1: removing stopSampling() from the hide path left the equivalent behavioral test passing anyway, because the loop's own lifecyclePhase guard alone was enough — this checks the Task reference directly")
    }

    @Test func tearDownReleasesTheSamplingTaskReference() {
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil })
        content.setUp(visible: true)
        #expect(content.isSamplingTaskAlive)

        content.tearDown()
        #expect(content.isSamplingTaskAlive == false)
    }

    // MARK: - Disclosure content honesty (#0357)
    //
    // `openFilesState`/`childProcessesState` must never collapse "never
    // asked," "asked, kernel refused," and "asked, here is the real
    // (possibly empty) answer" into a single measured-looking value — that
    // collapse (`?? []` feeding a `DisclosureGroup`'s `(0)` label) was the
    // bug this issue fixed. Each state below is driven the same way the
    // rest of this file drives `runState` itself: real processes for
    // `.running`/`.exited`/`.permissionDenied`, the injected
    // `coreMetricsProvider` seam for `.unavailable` (no real process in
    // this codebase has ever produced that errno).

    @Test func runningBeforeFirstExpansionIsNotLoadedNotAZero() {
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil })
        content.setUp(visible: true)
        #expect(content.runState == .running)
        #expect(content.openFilesState == .notLoaded)
        #expect(content.childProcessesState == .notLoaded)
    }

    @Test func loadOpenFilesForARunningSameUserProcessYieldsLoadedNotUnavailable() async {
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil })
        content.setUp(visible: true)

        await content.loadOpenFiles()

        guard case .loaded = content.openFilesState else {
            Issue.record("expected .loaded for a same-uid running process, got \(content.openFilesState)")
            return
        }
    }

    @Test func loadChildProcessesForARunningProcessYieldsLoaded() async {
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil })
        content.setUp(visible: true)

        await content.loadChildProcesses()

        guard case .loaded = content.childProcessesState else {
            Issue.record("expected .loaded (even if the list is empty), got \(content.childProcessesState)")
            return
        }
    }

    /// The direct regression test for problem 1 in the issue: a dead pid's
    /// `listOpenFileDescriptors` call returns `nil` (`ESRCH`) — that must
    /// surface as `.unavailable`, never as `.loaded([])`, which would read
    /// on screen as a confident, measured "Open Files (0)" for a process
    /// that no longer exists to measure.
    @Test func loadOpenFilesForAnExitedProcessIsUnavailableNeverALoadedZero() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["0.05"]
        let exited = ChildProcessFixture.exitEvent(of: process)
        try process.run()
        let pid = process.processIdentifier
        guard await exited() else { Issue.record("sleep 0.05 never exited"); return }

        let content = ProcessStatusPaneContent(target: .pinned(pid), tabLookup: { _ in nil })
        content.setUp(visible: true)
        guard case .exited = content.runState else {
            Issue.record("expected .exited, got \(content.runState)")
            return
        }

        await content.loadOpenFiles()

        #expect(content.openFilesState == .unavailable, "a dead pid's fd listing must be .unavailable, never a fabricated .loaded([])")
    }

    /// `.permissionDenied`'s `snapshot` still carries a real pid (§1.6 —
    /// identity resolves even though metrics don't), so `loadOpenFiles()`
    /// still attempts the real call — which fails `EPERM` for a
    /// different-uid target, distinct from the exited case's `ESRCH`, but
    /// the same honest `.unavailable` outcome.
    @Test func loadOpenFilesForAPermissionDeniedProcessIsUnavailable() async {
        let content = ProcessStatusPaneContent(target: .pinned(1), tabLookup: { _ in nil }) // launchd
        content.setUp(visible: true)
        #expect(content.runState == .permissionDenied)

        await content.loadOpenFiles()

        #expect(content.openFilesState == .unavailable)
    }

    /// Pins content-layer behavior only — `ProcessStatusPaneView` hides the
    /// whole `disclosures` section outside `.running`, so this call path
    /// never actually reaches the screen while `runState == .unavailable`.
    /// What this test protects is `loadOpenFiles()`'s own contract: it must
    /// key strictly off the real `ProcessInspector` call's own success or
    /// failure, never off `runState`, because `.unavailable` (#0356's
    /// unexpected-errno state) only means the *core metrics* sample
    /// failed — `listOpenFileDescriptors` is a separate, unmocked
    /// `ProcessInspector` call, so for a still-alive, still-readable pid it
    /// can genuinely succeed even while `runState` reads `.unavailable`.
    /// If a future change ever gates `loadOpenFiles()` on `runState`
    /// directly (rather than the view gating whether the section is shown
    /// at all), this test would catch that regression at the content layer
    /// even though the view-level symptom would be invisible today.
    @Test func loadOpenFilesStillWorksForALivePidWhoseCoreMetricsSampleIsUnavailable() async {
        let shouldFail = FailureSwitch()
        let content = ProcessStatusPaneContent(
            target: .pinned(getpid()),
            tabLookup: { _ in nil },
            coreMetricsProvider: { pid in
                shouldFail.on ? .failure(.unexpected(errno: 99)) : ProcessInspector.coreMetrics(pid: pid)
            }
        )
        content.setUp(visible: true) // establishes a real snapshot (with this live pid) first
        #expect(content.runState == .running)

        shouldFail.on = true
        content.sampleNowForTesting()
        #expect(content.runState == .unavailable)
        #expect(content.snapshot?.pid == getpid(), "the last-known snapshot (and its pid) is kept, not cleared, on .unexpected")

        await content.loadOpenFiles()

        guard case .loaded = content.openFilesState else {
            Issue.record("expected .loaded for this still-alive, still-readable pid, got \(content.openFilesState)")
            return
        }
    }

    @Test func retargetResetsDisclosureStateToNotLoaded() async {
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil })
        content.setUp(visible: true)
        await content.loadOpenFiles()
        await content.loadChildProcesses()
        guard case .loaded = content.openFilesState else {
            Issue.record("precondition failed: expected .loaded before retargeting")
            return
        }

        content.retarget(to: .pinned(1)) // launchd

        #expect(content.openFilesState == .notLoaded, "a disclosure loaded for the old target must not linger and be shown as if it described the new one")
        #expect(content.childProcessesState == .notLoaded)
    }

    /// The direct regression test for review round 1's B1: retargeting (or
    /// its `watchInstead(child:)` special case) while Child Processes is
    /// still expanded must not leave the section stuck on `.notLoaded`
    /// ("Loading…" forever, since nothing re-expands it to trigger another
    /// load) — the content object must reload it immediately for the new
    /// pid as part of the same retarget, because `watchInstead` is reached
    /// from a button *inside* the expanded Child Processes body itself, so
    /// this exact sequence happens on every real use of that affordance.
    ///
    /// Injects a `.success` sample for the watched pid (an arbitrary pid
    /// nothing else in this process tree owns, so there is no ambiguity
    /// about which branch produced the result) so the pane lands in
    /// `.running` — the only state `ProcessStatusPaneView` shows
    /// disclosures in, and the branch of `sample(pid:)` that resets and
    /// reloads them.
    @Test func watchInsteadWhileChildProcessesIsExpandedReloadsForTheNewPidRatherThanStickingOnNotLoaded() async {
        let watchedPid: pid_t = 424_242
        let watched = ProcessInspector.ChildProcess(id: watchedPid, name: "watched", startSeconds: 1_700_000_000, startMicroseconds: 7)
        let content = ProcessStatusPaneContent(
            target: .pinned(getpid()),
            tabLookup: { _ in nil },
            coreMetricsProvider: { pid in
                pid == watchedPid
                    ? .success(ProcessInspector.CoreMetrics(residentBytes: 0, physFootprintBytes: 0, threadCount: 1, openFileCount: 0, cpuTicksUser: 0, cpuTicksSystem: 0))
                    : ProcessInspector.coreMetrics(pid: pid)
            },
            identityReader: { pid in
                pid == watchedPid ? watched.listedIdentity : ProcessInspector.listedIdentity(pid: pid)
            }
        )
        content.setUp(visible: true)
        content.setChildProcessesExpanded(true)
        await content.childProcessesLoad?.value
        guard case .loaded = content.childProcessesState else {
            Issue.record("precondition failed: expected .loaded before watching a different pid")
            return
        }

        content.watchInstead(child: watched)
        await content.childProcessesLoad?.value

        #expect(content.runState == .running, "the injected provider must answer .success for the watched pid, landing sample(pid:) in the .success branch this test targets — not .permissionDenied/.exited")
        #expect(content.isChildrenExpanded, "the section's own expansion state must survive the retarget")
        guard case .loaded = content.childProcessesState else {
            Issue.record("expected an immediate reload to .loaded for the watched pid, got \(content.childProcessesState) — an expanded section must not stick on .notLoaded until manually collapsed and re-expanded")
            return
        }
    }

    // MARK: - Source seam (#0890)

    @Test func initStartsTheSourcePausedWithTheTargetAndInterval() {
        let fake = FakeProcessStatusSource()
        _ = ProcessStatusPaneContent(target: .pinned(7), samplingInterval: .milliseconds(250), source: fake)
        #expect(fake.starts.count == 1)
        #expect(fake.starts.first?.target == .pinned(7))
        #expect(fake.starts.first?.interval == .milliseconds(250))
        #expect(fake.starts.first?.paused == true)
        #expect(fake.pausedCalls.isEmpty)
    }

    @Test func aPickOnThisMacIsUnchanged() {
        let fake = FakeProcessStatusSource()
        let content = ProcessStatusPaneContent(target: .followingName("node"), source: fake)
        content.setUp(visible: true)
        content.pin(process: ProcessInspector.RunningProcess(id: 7, name: "vite", startSeconds: 1_700_000_000))
        #expect(content.target == .pinned(7))
        #expect(content.snapshot == nil)
        #expect(fake.retargets.count == 1)
        #expect(fake.retargets.first?.target == .pinned(7))
        #expect(fake.retargets.first?.seedPid == nil)
        #expect(fake.pins.isEmpty)
    }

    @Test func setUpVisibleResumesTheSourceAndSetUpHiddenLeavesItPaused() {
        let visibleFake = FakeProcessStatusSource()
        let visible = ProcessStatusPaneContent(target: .pinned(7), source: visibleFake)
        visible.setUp(visible: true)
        #expect(visibleFake.pausedCalls == [false])

        let hiddenFake = FakeProcessStatusSource()
        let hidden = ProcessStatusPaneContent(target: .pinned(7), source: hiddenFake)
        hidden.setUp(visible: false)
        #expect(hiddenFake.pausedCalls == [])
    }

    @Test func aDeliveredSampleIsPublished() {
        let fake = FakeProcessStatusSource()
        let content = ProcessStatusPaneContent(target: .pinned(7), source: fake)
        content.setUp(visible: true)
        let delivered = ProcessStatusSample(
            runState: .waiting,
            snapshot: seamSnapshot(pid: 7, cpuPercent: 12),
            lastSampleAt: Date(timeIntervalSince1970: 100),
            lastSeenAt: Date(timeIntervalSince1970: 90),
            hasNoSelection: false
        )
        fake.deliver(delivered)
        #expect(content.runState == .waiting)
        #expect(content.snapshot == delivered.snapshot)
        #expect(content.lastSampleAt == Date(timeIntervalSince1970: 100))
        #expect(content.lastSeenAt == Date(timeIntervalSince1970: 90))
        #expect(content.hasNoSelection == false)
    }

    @Test func aPidChangeInTheDeliveredSnapshotRefreshesTheDisclosures() async {
        let fake = FakeProcessStatusSource()
        fake.openFilesByPid[getpid()] = []
        fake.childrenByPid[getpid()] = []
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), source: fake)
        content.setUp(visible: true)
        fake.deliver(seamSample(pid: getpid()))
        content.setOpenFilesExpanded(true)
        await content.openFilesLoad?.value
        await content.loadChildProcesses()
        guard case .loaded = content.openFilesState, case .loaded = content.childProcessesState else {
            Issue.record("precondition failed: both disclosures must load for this test process")
            return
        }

        fake.deliver(seamSample(pid: 1)) // no scripted answer: the source fails the read
        await content.openFilesLoad?.value

        #expect(content.openFilesState == .unavailable, "an expanded section reloads for the new pid")
        #expect(content.childProcessesState == .notLoaded, "a collapsed section resets for the new pid")
    }

    @Test func aSamePidDeliveryLeavesTheDisclosuresAlone() async {
        let fake = FakeProcessStatusSource()
        fake.childrenByPid[getpid()] = []
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), source: fake)
        content.setUp(visible: true)
        fake.deliver(seamSample(pid: getpid()))
        await content.loadChildProcesses()
        fake.deliver(seamSample(pid: getpid(), cpuPercent: 55))
        guard case .loaded = content.childProcessesState else {
            Issue.record("a delivery for the same pid must not reset the disclosures, got \(content.childProcessesState)")
            return
        }
        #expect(content.snapshot?.cpuPercent == 55)
    }

    @Test func hidingPausesTheSourceAndShowingResumesIt() {
        let fake = FakeProcessStatusSource()
        let content = ProcessStatusPaneContent(target: .pinned(7), source: fake)
        content.setUp(visible: true)
        content.setVisible(false)
        content.setVisible(true)
        content.setVisible(true)
        #expect(fake.pausedCalls == [false, true, false])
    }

    @Test func tearDownStopsTheSourceOnceAndLaterDeliveriesAreNotPublished() {
        let fake = FakeProcessStatusSource()
        let content = ProcessStatusPaneContent(target: .pinned(7), source: fake)
        content.setUp(visible: true)
        content.tearDown()
        content.tearDown()
        #expect(fake.stopCount == 1)
        fake.deliver(seamSample(pid: 7))
        #expect(content.snapshot == nil)
    }

    @Test func retargetReachesTheSourceAndResetsPublishedState() {
        let fake = FakeProcessStatusSource()
        let content = ProcessStatusPaneContent(target: .pinned(7), source: fake)
        content.setUp(visible: true)
        var running = seamSample(pid: 7)
        running.lastSeenAt = Date(timeIntervalSince1970: 50)
        running.runState = .unavailable
        fake.deliver(running)

        content.retarget(to: .followingName("x"), seedPid: 5)

        #expect(fake.retargets.count == 1)
        #expect(fake.retargets.first?.target == .followingName("x"))
        #expect(fake.retargets.first?.seedPid == 5)
        #expect(content.target == .followingName("x"))
        #expect(content.snapshot == nil)
        #expect(content.runState == .running)
        #expect(content.lastSeenAt == nil)
        #expect(content.hasNoSelection == false)
    }

    @Test func stopFollowingNamePinsTheSourcesFollowedPid() {
        let fake = FakeProcessStatusSource()
        fake.followedPid = 42
        let content = ProcessStatusPaneContent(target: .followingName("x"), source: fake)
        content.stopFollowingName()
        #expect(fake.retargets.last?.target == .pinned(42))
        #expect(fake.retargets.last?.seedPid == nil)
    }

    @Test func pauseAndResumeWriteNoObservedState() {
        let fake = FakeProcessStatusSource()
        let content = ProcessStatusPaneContent(target: .pinned(7), source: fake)
        content.setUp(visible: true)
        fake.deliver(seamSample(pid: 7))
        let flag = ProcessStatusChangeFlag()
        withObservationTracking {
            _ = content.runState
            _ = content.snapshot
            _ = content.lastSeenAt
            _ = content.hasNoSelection
            _ = content.target
            _ = content.openFilesState
            _ = content.childProcessesState
        } onChange: {
            flag.fired = true
        }
        content.setVisible(false)
        content.setVisible(true)
        #expect(flag.fired == false)
    }

    // MARK: - On-demand reads through the source (#0892)

    private func deliveredContent(pid: pid_t, fake: FakeProcessStatusSource) -> ProcessStatusPaneContent {
        let content = ProcessStatusPaneContent(target: .pinned(pid), source: fake)
        content.setUp(visible: true)
        fake.deliver(seamSample(pid: pid))
        return content
    }

    @Test func loadOpenFilesAsksTheSourceForTheSnapshotPid() async {
        let fake = FakeProcessStatusSource()
        let fd = ProcessInspector.OpenFileDescriptor(id: 3, kind: .file, path: "/tmp/x")
        fake.openFilesByPid[7] = [fd]
        let content = deliveredContent(pid: 7, fake: fake)
        await content.loadOpenFiles()
        #expect(fake.openFilesCalls == [7])
        #expect(content.openFilesState == .loaded([fd]))
    }

    @Test func loadChildProcessesAsksTheSourceForTheSnapshotPid() async {
        let fake = FakeProcessStatusSource()
        let child = ProcessInspector.ChildProcess(id: 70, name: "child", startSeconds: 1, startMicroseconds: 0)
        fake.childrenByPid[7] = [child]
        let content = deliveredContent(pid: 7, fake: fake)
        await content.loadChildProcesses()
        #expect(fake.childrenCalls == [7])
        #expect(content.childProcessesState == .loaded([child]))
    }

    @Test func aNilAnswerFromTheSourceIsUnavailable() async {
        let fake = FakeProcessStatusSource()
        let content = deliveredContent(pid: 7, fake: fake)
        await content.loadOpenFiles()
        await content.loadChildProcesses()
        #expect(content.openFilesState == .unavailable)
        #expect(content.childProcessesState == .unavailable)
    }

    @Test func expandingOpenFilesLoadsThroughTheSource() async {
        let fake = FakeProcessStatusSource()
        fake.openFilesByPid[7] = []
        let content = deliveredContent(pid: 7, fake: fake)
        content.setOpenFilesExpanded(true)
        await content.openFilesLoad?.value
        #expect(fake.openFilesCalls == [7])
        #expect(content.openFilesState == .loaded([]))
    }

    /// Starts `load`, waits until its read has reached the held source, runs
    /// `interrupt`, then releases the read and waits for the load to finish.
    private func runHeldLoad(
        fake: FakeProcessStatusSource,
        load: @escaping @MainActor () async -> Void,
        interrupt: () -> Void
    ) async {
        fake.holdsReads = true
        let requests = fake.readRequests
        let task = Task { await load() }
        let reached = await awaitBoundedValue {
            var iterator = requests.makeAsyncIterator()
            return await iterator.next()
        }
        #expect(reached == 7, "the held read must reach the source")
        interrupt()
        fake.releaseHeldReads()
        let finished = await awaitBounded { await task.value }
        #expect(finished, "the load must finish once the read is released")
    }

    @Test func anOpenFilesLoadAnsweredAfterThePidChangedIsNotPublished() async {
        let fake = FakeProcessStatusSource()
        fake.openFilesByPid[7] = []
        let content = deliveredContent(pid: 7, fake: fake)
        await runHeldLoad(fake: fake, load: { await content.loadOpenFiles() }) {
            fake.deliver(seamSample(pid: 8))
        }
        #expect(content.openFilesState == .notLoaded)
    }

    @Test func aChildProcessesLoadAnsweredAfterThePidChangedIsNotPublished() async {
        let fake = FakeProcessStatusSource()
        fake.childrenByPid[7] = []
        let content = deliveredContent(pid: 7, fake: fake)
        await runHeldLoad(fake: fake, load: { await content.loadChildProcesses() }) {
            fake.deliver(seamSample(pid: 8))
        }
        #expect(content.childProcessesState == .notLoaded)
    }

    @Test func aLoadAnsweredAfterRetargetIsNotPublished() async {
        let fake = FakeProcessStatusSource()
        fake.openFilesByPid[7] = []
        let content = deliveredContent(pid: 7, fake: fake)
        await runHeldLoad(fake: fake, load: { await content.loadOpenFiles() }) {
            content.retarget(to: .pinned(9))
        }
        #expect(content.openFilesState == .notLoaded)
    }

    @Test func aLoadAnsweredAfterTearDownIsNotPublished() async {
        let fake = FakeProcessStatusSource()
        fake.openFilesByPid[7] = []
        let content = deliveredContent(pid: 7, fake: fake)
        await runHeldLoad(fake: fake, load: { await content.loadOpenFiles() }) {
            content.tearDown()
        }
        #expect(content.openFilesState == .notLoaded)
    }

    @Test func runningProcessesComesFromTheSource() async {
        let fake = FakeProcessStatusSource()
        let listed = [ProcessInspector.RunningProcess(id: 11, name: "a"), ProcessInspector.RunningProcess(id: 12, name: "b")]
        fake.runningProcessesAnswer = listed
        let content = deliveredContent(pid: 7, fake: fake)
        let flag = ProcessStatusChangeFlag()
        withObservationTracking {
            _ = content.runState
            _ = content.snapshot
            _ = content.target
            _ = content.openFilesState
            _ = content.childProcessesState
        } onChange: {
            flag.fired = true
        }
        let answer = await content.runningProcesses()
        #expect(answer == listed)
        #expect(fake.runningProcessesCount == 1)
        #expect(flag.fired == false)
    }

    // MARK: - LocalProcessStatusSource (#0890)

    @Test func localSourceAnswersOnDemandReadsFromThisMac() async {
        let source = LocalSourceWorld().makeSource()
        #expect(await source.openFiles(pid: getpid()) != nil)
        #expect(await source.children(pid: getpid()) != nil)
        let processes = await source.runningProcesses()
        #expect(processes?.contains { $0.id == getpid() } == true)
    }

    @Test func localSourceStartedPausedSamplesNothing() async {
        let world = LocalSourceWorld()
        let source = world.makeSource()
        source.start(target: .pinned(getpid()), interval: .milliseconds(20), paused: true) { world.deliveries.append($0) }
        #expect(world.metricsCalls.isEmpty)
        #expect(world.deliveries.isEmpty)
        await source.refresh()
        #expect(world.metricsCalls.isEmpty)
        #expect(world.deliveries.isEmpty)
        #expect(world.clock.pendingCount == 0)
    }

    @Test func localSourceResumeDeliversOnceAtOnceThenOncePerTick() async {
        let world = LocalSourceWorld()
        let source = world.makeSource()
        defer { source.stop() }
        source.start(target: .pinned(getpid()), interval: .milliseconds(20), paused: true) { world.deliveries.append($0) }
        source.setPaused(false)
        #expect(world.deliveries.count == 1)
        #expect(world.deliveries.last?.snapshot?.pid == getpid())

        guard await world.clock.waitForSleepers(1) else {
            Issue.record("the sampling loop never parked on the clock")
            return
        }
        _ = await world.clock.advance(by: .milliseconds(20))
        guard await world.clock.waitForSleepers(1) else {
            Issue.record("the sampling loop never parked again after its tick")
            return
        }
        #expect(world.deliveries.count == 2)
    }

    @Test func localSourcePauseCancelsTheTickAndDeliversNothing() async {
        let world = LocalSourceWorld()
        let source = world.makeSource()
        defer { source.stop() }
        source.start(target: .pinned(getpid()), interval: .milliseconds(20), paused: false) { world.deliveries.append($0) }
        guard await world.clock.waitForSleepers(1) else {
            Issue.record("the sampling loop never parked on the clock")
            return
        }
        let delivered = world.deliveries.count
        source.setPaused(true)
        #expect(world.clock.pendingCount == 0)
        _ = await world.clock.advance(by: .milliseconds(20 * 5))
        #expect(world.deliveries.count == delivered)
        source.setPaused(true)
        #expect(world.deliveries.count == delivered)
        #expect(source.isSamplingTaskAlive == false)
    }

    @Test func localSourceRetargetWhileRunningDeliversTheNewTargetAtOnce() {
        let world = LocalSourceWorld()
        let source = world.makeSource()
        defer { source.stop() }
        source.start(target: .pinned(501), interval: .seconds(60), paused: false) { world.deliveries.append($0) }
        source.retarget(.pinned(502), seedPid: nil)
        #expect(world.deliveries.last?.snapshot?.pid == 502)
        #expect(world.metricsCalls.last == 502)
    }

    @Test func localSourceRetargetWhilePausedStoresAndDeliversNothing() {
        let world = LocalSourceWorld()
        let seed: pid_t = 777
        world.identities[seed] = ProcessInspector.ListedIdentity(name: "app", startSeconds: 1, startMicroseconds: 0)
        let source = world.makeSource()
        defer { source.stop() }
        source.start(target: nil, interval: .seconds(60), paused: true) { world.deliveries.append($0) }

        source.retarget(.followingName("app"), seedPid: seed)

        #expect(source.followedPid == seed)
        #expect(world.deliveries.isEmpty)
        source.setPaused(false)
        #expect(world.deliveries.count == 1)
        #expect(world.deliveries.last?.snapshot?.pid == seed)
    }

    @Test func localSourceTombstoneStopsSamplingAndResumeDoesNotResample() {
        let world = LocalSourceWorld()
        world.metrics = { _ in .failure(.processNotFound) }
        let source = world.makeSource()
        defer { source.stop() }
        source.start(target: .pinned(501), interval: .seconds(60), paused: true) { world.deliveries.append($0) }
        source.setPaused(false)
        #expect(world.deliveries.count == 1)
        #expect(world.deliveries.last?.runState == .exited)
        #expect(source.isSamplingTaskAlive == false)
        let calls = world.metricsCalls.count

        source.setPaused(true)
        source.setPaused(false)
        #expect(world.deliveries.count == 1)
        #expect(world.metricsCalls.count == calls)
    }

    @Test func localSourceStopIsFinal() async {
        let world = LocalSourceWorld()
        let source = world.makeSource()
        source.start(target: .pinned(getpid()), interval: .milliseconds(20), paused: false) { world.deliveries.append($0) }
        guard await world.clock.waitForSleepers(1) else {
            Issue.record("the sampling loop never parked on the clock")
            return
        }
        let delivered = world.deliveries.count
        source.stop()
        #expect(source.isSamplingTaskAlive == false)
        #expect(world.clock.pendingCount == 0)

        source.setPaused(false)
        source.retarget(.pinned(502), seedPid: nil)
        await source.refresh()
        source.sampleNowForTesting()
        source.stop()
        #expect(world.deliveries.count == delivered)
    }

    @Test func localSourceRefreshDeliversOnceWhileRunning() async {
        let world = LocalSourceWorld()
        let source = world.makeSource()
        defer { source.stop() }
        source.start(target: .pinned(getpid()), interval: .seconds(60), paused: false) { world.deliveries.append($0) }
        let delivered = world.deliveries.count
        let calls = world.metricsCalls.count
        await source.refresh()
        #expect(world.deliveries.count == delivered + 1)
        #expect(world.metricsCalls.count == calls + 1)
    }

    private func seamSnapshot(pid: pid_t, cpuPercent: Double? = 1) -> ProcessStatusPaneContent.Snapshot {
        ProcessStatusPaneContent.Snapshot(
            pid: pid,
            name: "p\(pid)",
            listedName: nil,
            executablePath: nil,
            commandLine: nil,
            cpuPercent: cpuPercent,
            physFootprintBytes: 1,
            residentBytes: 1,
            threadCount: 1,
            openFileCount: 1
        )
    }

    private func seamSample(pid: pid_t?, runState: ProcessStatusPaneContent.RunState = .running, cpuPercent: Double? = 1) -> ProcessStatusSample {
        ProcessStatusSample(
            runState: runState,
            snapshot: pid.map { seamSnapshot(pid: $0, cpuPercent: cpuPercent) },
            lastSampleAt: Date(timeIntervalSince1970: 10),
            lastSeenAt: nil,
            hasNoSelection: pid == nil
        )
    }

    // MARK: - Restored pins

    private static let restoredIdentity = ProcessInspector.ListedIdentity(name: "node", startSeconds: 1_700_000_123, startMicroseconds: 456)

    private func restoredPin(reader: ProcessInspector.ListedIdentity?, metricsCalls: SampleCounter) -> ProcessStatusPaneContent {
        ProcessStatusPaneContent(
            target: .pinned(4242),
            restoredPin: .init(identity: Self.restoredIdentity),
            tabLookup: { _ in nil },
            coreMetricsProvider: { _ in
                metricsCalls.count += 1
                return .success(Self.fixedMetrics)
            },
            clock: TestClock(),
            identityReader: { _ in reader }
        )
    }

    @Test func restoredPinWithMatchingIdentitySamples() {
        let calls = SampleCounter()
        let content = restoredPin(reader: Self.restoredIdentity, metricsCalls: calls)
        content.setUp(visible: true)
        defer { content.tearDown() }
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 4242)
        #expect(calls.count == 1)
        #expect(content.pinnedIdentity == Self.restoredIdentity)
    }

    @Test func restoredPinWithADifferentProcessEndsAsExited() {
        let calls = SampleCounter()
        var other = Self.restoredIdentity
        other.startSeconds += 60
        let content = restoredPin(reader: other, metricsCalls: calls)
        content.setUp(visible: true)
        defer { content.tearDown() }
        #expect(content.runState == .exited)
        #expect(calls.count == 0)
        #expect(!content.isSamplingTaskAlive)
    }

    @Test func restoredPinWithAGonePidEndsAsExited() {
        let calls = SampleCounter()
        let content = restoredPin(reader: nil, metricsCalls: calls)
        content.setUp(visible: true)
        defer { content.tearDown() }
        #expect(content.runState == .exited)
        #expect(calls.count == 0)
    }

    @Test func restoredPinWithNoIdentityEndsAsExitedWithoutSampling() {
        let metricsCalls = SampleCounter()
        let reads = SampleCounter()
        let content = ProcessStatusPaneContent(
            target: .pinned(4242),
            restoredPin: .init(identity: nil),
            tabLookup: { _ in nil },
            coreMetricsProvider: { _ in
                metricsCalls.count += 1
                return .success(Self.fixedMetrics)
            },
            clock: TestClock(),
            identityReader: { _ in
                reads.count += 1
                return Self.restoredIdentity
            }
        )
        content.setUp(visible: true)
        defer { content.tearDown() }
        #expect(content.runState == .exited)
        #expect(metricsCalls.count == 0)
        #expect(reads.count == 0)
        #expect(!content.isSamplingTaskAlive)
    }

    @Test func pinnedIdentityIsRecordedOnFirstResolveAndClearedOnRetarget() {
        let reader = ScriptedIdentity(Self.restoredIdentity)
        let content = pinned(reader)
        #expect(content.pinnedIdentity == nil)
        content.sampleNowForTesting()
        #expect(content.pinnedIdentity == Self.restoredIdentity)
        reader.identity?.name = "other"
        content.sampleNowForTesting()
        #expect(content.pinnedIdentity == Self.restoredIdentity, "a later look compares and never replaces the recorded identity")
        content.retarget(to: .pinned(5))
        #expect(content.pinnedIdentity == nil)
    }

    // MARK: - A pinned pid that is used again

    /// The process table has no record of the pid unless a test adds one.
    private func pinned(_ reader: ScriptedIdentity, table: FakeProcessTable = FakeProcessTable(tabID: UUID())) -> ProcessStatusPaneContent {
        ProcessStatusPaneContent(
            target: .pinned(4242),
            tabLookup: { _ in nil },
            coreMetricsProvider: { _ in reader.isOtherUsers ? .failure(.permissionDenied) : .success(Self.fixedMetrics) },
            clock: TestClock(),
            identityReader: { _ in reader.isOtherUsers ? nil : reader.identity },
            workingDirectoryReader: { _ in nil },
            processTable: table
        )
    }

    private static func record(startSeconds: UInt64) -> ProcessRecord {
        ProcessRecord(pid: 4242, ppid: 1, pgid: 4242, uid: 0, startSeconds: startSeconds, startMicroseconds: 456)
    }

    /// Another user's process: only the process table can tell when it began.
    @Test func aPinnedPidTakenByAnotherUsersProcessIsShownAsExited() throws {
        let reader = ScriptedIdentity(Self.restoredIdentity)
        let table = FakeProcessTable(tabID: UUID())
        let content = pinned(reader, table: table)
        defer { content.tearDown() }
        content.setUp(visible: true)
        let last = try #require(content.snapshot)
        reader.isOtherUsers = true
        table.add(Self.record(startSeconds: 1_700_009_999))
        content.sampleNowForTesting()
        #expect(content.runState == .exited)
        #expect(content.snapshot == last)
        #expect(!content.isSamplingTaskAlive)
    }

    /// Such as `sudo` in place of the pinned program: unreadable, same start.
    @Test func aPinnedProcessThatChangesItsUserIsNotShownAsExited() {
        let reader = ScriptedIdentity(Self.restoredIdentity)
        let table = FakeProcessTable(tabID: UUID())
        table.add(Self.record(startSeconds: Self.restoredIdentity.startSeconds))
        let content = pinned(reader, table: table)
        defer { content.tearDown() }
        content.setUp(visible: true)
        reader.isOtherUsers = true
        content.sampleNowForTesting()
        #expect(content.runState == .permissionDenied)
        #expect(content.isSamplingTaskAlive)
    }

    @Test func aPinOnAnotherUsersProcessNoticesReuseToo() {
        let reader = ScriptedIdentity(nil)
        reader.isOtherUsers = true
        let table = FakeProcessTable(tabID: UUID())
        table.add(Self.record(startSeconds: 50))
        let content = pinned(reader, table: table)
        defer { content.tearDown() }
        content.setUp(visible: true)
        #expect(content.runState == .permissionDenied)
        table.add(Self.record(startSeconds: 60))
        content.sampleNowForTesting()
        #expect(content.runState == .exited)
    }

    private static let reusedIdentity = ProcessInspector.ListedIdentity(name: "mds_worker", startSeconds: 1_700_009_999, startMicroseconds: 0)

    @Test func aPinnedPidReusedWhileHiddenIsNotShownAsRunning() {
        let reader = ScriptedIdentity(Self.restoredIdentity)
        let content = pinned(reader)
        defer { content.tearDown() }
        content.setUp(visible: true)
        #expect(content.runState == .running)
        content.setVisible(false)
        reader.identity = Self.reusedIdentity
        content.setVisible(true)
        #expect(content.runState == .exited)
        #expect(!content.isSamplingTaskAlive)
    }

    @Test func aPinnedPidReusedWhileVisibleIsShownAsExited() {
        let reader = ScriptedIdentity(Self.restoredIdentity)
        let content = pinned(reader)
        defer { content.tearDown() }
        content.setUp(visible: true)
        // The same name, so only the start time tells them apart.
        reader.identity?.startMicroseconds += 1
        content.sampleNowForTesting()
        #expect(content.runState == .exited)
        #expect(!content.isSamplingTaskAlive)
    }

    @Test func aPinnedProcessThatExecsStaysRunning() {
        let reader = ScriptedIdentity(Self.restoredIdentity)
        let content = pinned(reader)
        defer { content.tearDown() }
        content.setUp(visible: true)
        reader.identity?.name = "python3"
        content.sampleNowForTesting()
        #expect(content.runState == .running)
        #expect(content.isSamplingTaskAlive)
    }

    /// Neither the identity nor the process table has a start time.
    @Test func anUnreadableIdentityKeepsAPinnedProcess() {
        let reader = ScriptedIdentity(Self.restoredIdentity)
        let content = pinned(reader)
        defer { content.tearDown() }
        content.setUp(visible: true)
        reader.identity = nil
        content.sampleNowForTesting()
        #expect(content.runState == .running)
        #expect(content.isSamplingTaskAlive)
    }

    @Test func theLastFiguresStayAfterReuse() throws {
        let reader = ScriptedIdentity(Self.restoredIdentity)
        let content = pinned(reader)
        defer { content.tearDown() }
        content.setUp(visible: true)
        let last = try #require(content.snapshot)
        let sampledAt = try #require(content.lastSampleAt)
        reader.identity = Self.reusedIdentity
        content.sampleNowForTesting()
        #expect(content.snapshot == last)
        #expect(content.lastSeenAt == sampledAt)
    }

    // MARK: - Watch this instead (#0935)

    private static let listedChild = ProcessInspector.ChildProcess(id: 4343, name: "node", startSeconds: 1_700_000_500, startMicroseconds: 250)

    private func watchingContent(reader: ProcessInspector.ListedIdentity?, metricsCalls: SampleCounter, reads: SampleCounter = SampleCounter()) -> ProcessStatusPaneContent {
        ProcessStatusPaneContent(
            target: nil,
            tabLookup: { _ in nil },
            coreMetricsProvider: { _ in
                metricsCalls.count += 1
                return .success(Self.fixedMetrics)
            },
            clock: TestClock(),
            identityReader: { _ in
                reads.count += 1
                return reader
            }
        )
    }

    @Test func watchInsteadAfterPidReuseShowsExitedWithoutSampling() {
        let calls = SampleCounter()
        var reused = Self.listedChild.listedIdentity
        reused.startSeconds += 60
        let content = watchingContent(reader: reused, metricsCalls: calls)
        content.setUp(visible: true)
        defer { content.tearDown() }

        content.watchInstead(child: Self.listedChild)
        #expect(content.target == .pinned(Self.listedChild.id))
        #expect(content.runState == .exited)
        #expect(calls.count == 0)
        #expect(!content.isSamplingTaskAlive)
        #expect(content.snapshot == nil)
    }

    @Test func watchInsteadWithAMatchingChildSamplesAndRecordsItsIdentity() {
        let calls = SampleCounter()
        let content = watchingContent(reader: Self.listedChild.listedIdentity, metricsCalls: calls)
        content.setUp(visible: true)
        defer { content.tearDown() }

        content.watchInstead(child: Self.listedChild)
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == Self.listedChild.id)
        #expect(calls.count == 1)
        #expect(content.pinnedIdentity == Self.listedChild.listedIdentity)
    }

    @Test func watchInsteadWhilePausedChecksTheChildOnResume() {
        let calls = SampleCounter()
        let reads = SampleCounter()
        var reused = Self.listedChild.listedIdentity
        reused.startMicroseconds += 1
        let content = watchingContent(reader: reused, metricsCalls: calls, reads: reads)
        content.setUp(visible: false)
        defer { content.tearDown() }

        content.watchInstead(child: Self.listedChild)
        #expect(reads.count == 0, "a paused source reads nothing")
        #expect(content.runState == .running)
        content.setVisible(true)
        #expect(content.runState == .exited)
        #expect(calls.count == 0)
    }

    @Test func watchInsteadHandsTheChildToTheSource() {
        let fake = FakeProcessStatusSource()
        let content = deliveredContent(pid: 7, fake: fake)
        content.watchInstead(child: Self.listedChild)
        #expect(fake.pins == [Self.listedChild])
        #expect(fake.retargets.isEmpty)
        #expect(content.target == .pinned(Self.listedChild.id))
        #expect(content.snapshot == nil)
        #expect(content.runState == .running)
        #expect(content.lastSampleAt == nil)
        #expect(content.openFilesState == .notLoaded)
        #expect(content.childProcessesState == .notLoaded)
    }

    // MARK: - Folder (#0935)

    private func folderContent(metrics: Result<ProcessInspector.CoreMetrics, ProcessInspector.SampleFailure> = .success(fixedMetrics),
                               folder: @escaping () -> String?) -> ProcessStatusPaneContent {
        ProcessStatusPaneContent(
            target: .pinned(4242),
            tabLookup: { _ in nil },
            coreMetricsProvider: { _ in metrics },
            clock: TestClock(),
            identityReader: { _ in Self.restoredIdentity },
            workingDirectoryReader: { _ in folder() }
        )
    }

    @Test func workingDirectoryIsSampledWithEachTick() {
        var folder: String? = "/Users/me/one"
        let content = folderContent { folder }
        content.sampleNowForTesting()
        #expect(content.snapshot?.workingDirectory == "/Users/me/one")
        folder = "/Users/me/two"
        content.sampleNowForTesting()
        #expect(content.snapshot?.workingDirectory == "/Users/me/two")
    }

    @Test func unreadableWorkingDirectoryIsNil() {
        let content = folderContent { nil }
        content.sampleNowForTesting()
        #expect(content.runState == .running)
        #expect(content.snapshot != nil)
        #expect(content.snapshot?.workingDirectory == nil)
    }

    @Test func permissionDeniedSnapshotHasNoWorkingDirectory() {
        let content = folderContent(metrics: .failure(.permissionDenied)) { "/Users/me/one" }
        content.sampleNowForTesting()
        #expect(content.runState == .permissionDenied)
        #expect(content.snapshot != nil)
        #expect(content.snapshot?.workingDirectory == nil)
    }

    @Test func displayedFolderAbbreviatesHomeOnlyOnThisMac() {
        let home = "/Users/me"
        #expect(ProcessStatusPaneContent.displayedFolder("/Users/me/src/app", isThisMac: true, home: home) == "~/src/app")
        #expect(ProcessStatusPaneContent.displayedFolder("/Users/me", isThisMac: true, home: home) == "~")
        #expect(ProcessStatusPaneContent.displayedFolder("/Users/meg/app", isThisMac: true, home: home) == "/Users/meg/app")
        #expect(ProcessStatusPaneContent.displayedFolder("/tmp", isThisMac: true, home: home) == "/tmp")
        #expect(ProcessStatusPaneContent.displayedFolder("/Users/me/src/app", isThisMac: false, home: home) == "/Users/me/src/app")
    }

    @Test func canRevealFolderOnlyOnThisMac() {
        var sample = seamSample(pid: 7)
        sample.snapshot?.workingDirectory = "/srv/app"

        let localFake = FakeProcessStatusSource()
        let local = ProcessStatusPaneContent(target: .pinned(7), source: localFake)
        local.setUp(visible: true)
        #expect(!local.canRevealFolder)
        localFake.deliver(sample)
        #expect(local.canRevealFolder)

        let remoteFake = FakeProcessStatusSource()
        let remote = ProcessStatusPaneContent(target: .pinned(7), source: remoteFake, server: RemoteDataFixtures.server)
        remote.setUp(visible: true)
        remoteFake.deliver(sample)
        #expect(remote.snapshot?.workingDirectory == "/srv/app")
        #expect(!remote.canRevealFolder)
    }
}

private nonisolated final class ProcessStatusChangeFlag: @unchecked Sendable {
    var fired = false
}

private final class FailureSwitch {
    var on = false
}

@MainActor
final class FakeProcessStatusSource: ProcessStatusSource {
    var starts: [(target: ProcessStatusPaneContent.Target?, interval: Duration, paused: Bool)] = []
    var pausedCalls: [Bool] = []
    var retargets: [(target: ProcessStatusPaneContent.Target?, seedPid: pid_t?)] = []
    var pins: [ProcessInspector.ChildProcess] = []
    var refreshCount = 0
    var stopCount = 0
    var followedPid: pid_t?
    var pinnedIdentity: ProcessInspector.ListedIdentity?
    private var onSample: (@MainActor (ProcessStatusSample) -> Void)?

    func start(target: ProcessStatusPaneContent.Target?, interval: Duration, paused: Bool, onSample: @escaping @MainActor (ProcessStatusSample) -> Void) {
        starts.append((target, interval, paused))
        self.onSample = onSample
    }

    func setPaused(_ paused: Bool) { pausedCalls.append(paused) }
    func retarget(_ target: ProcessStatusPaneContent.Target?, seedPid: pid_t?) { retargets.append((target, seedPid)) }
    func pin(child: ProcessInspector.ChildProcess) { pins.append(child) }
    func refresh() async { refreshCount += 1 }
    func stop() { stopCount += 1 }

    func deliver(_ sample: ProcessStatusSample) { onSample?(sample) }

    var openFilesByPid: [pid_t: [ProcessInspector.OpenFileDescriptor]] = [:]
    var childrenByPid: [pid_t: [ProcessInspector.ChildProcess]] = [:]
    var runningProcessesAnswer: [ProcessInspector.RunningProcess]?
    var openFilesCalls: [pid_t] = []
    var childrenCalls: [pid_t] = []
    var runningProcessesCount = 0

    /// With `holdsReads`, each read yields its pid on `readRequests` and
    /// parks until `releaseHeldReads()`.
    var holdsReads = false
    let readRequests: AsyncStream<pid_t>
    private let readRequestsContinuation: AsyncStream<pid_t>.Continuation
    private var heldReads: [CheckedContinuation<Void, Never>] = []

    init() {
        (readRequests, readRequestsContinuation) = AsyncStream<pid_t>.makeStream()
    }

    func releaseHeldReads() {
        let held = heldReads
        heldReads = []
        held.forEach { $0.resume() }
    }

    private func holdIfNeeded(_ pid: pid_t) async {
        guard holdsReads else { return }
        await withCheckedContinuation { continuation in
            heldReads.append(continuation)
            readRequestsContinuation.yield(pid)
        }
    }

    func openFiles(pid: pid_t) async -> [ProcessInspector.OpenFileDescriptor]? {
        openFilesCalls.append(pid)
        await holdIfNeeded(pid)
        return openFilesByPid[pid]
    }

    func children(pid: pid_t) async -> [ProcessInspector.ChildProcess]? {
        childrenCalls.append(pid)
        await holdIfNeeded(pid)
        return childrenByPid[pid]
    }

    func runningProcesses() async -> [ProcessInspector.RunningProcess]? {
        runningProcessesCount += 1
        return runningProcessesAnswer
    }
}

/// Scripted closures and a delivery log for driving `LocalProcessStatusSource` directly.
@MainActor
private final class LocalSourceWorld {
    let clock = TestClock()
    var deliveries: [ProcessStatusSample] = []
    var metricsCalls: [pid_t] = []
    var identities: [pid_t: ProcessInspector.ListedIdentity] = [:]
    var metrics: (pid_t) -> Result<ProcessInspector.CoreMetrics, ProcessInspector.SampleFailure> = { _ in
        .success(ProcessInspector.CoreMetrics(residentBytes: 4096, physFootprintBytes: 8192, threadCount: 3, openFileCount: 5, cpuTicksUser: 100, cpuTicksSystem: 50))
    }

    func makeSource() -> LocalProcessStatusSource {
        LocalProcessStatusSource(
            tabLookup: { _ in nil },
            coreMetricsProvider: { [unowned self] pid in
                self.metricsCalls.append(pid)
                return self.metrics(pid)
            },
            clock: clock,
            nameResolver: { _ in .notRunning },
            identityReader: { [unowned self] pid in self.identities[pid] }
        )
    }
}

@MainActor
private final class ScriptedIdentity {
    var identity: ProcessInspector.ListedIdentity?
    /// Nothing but the process table can read the process then.
    var isOtherUsers = false

    init(_ identity: ProcessInspector.ListedIdentity?) {
        self.identity = identity
    }
}

private final class SampleCounter {
    var count = 0
}

@MainActor
struct RemoteProcessStatusPaneContentTests {
    private let server = RemoteDataFixtures.server

    private func content(_ data: FakeRemoteData, target: ProcessStatusPaneContent.Target? = .pinned(42)) -> ProcessStatusPaneContent {
        ProcessStatusPaneContent(server: server, target: target, tabLookup: { _ in nil }, data: data)
    }

    private func process(_ data: FakeRemoteData) throws -> FakeRemoteSubscription {
        try #require(data.subscriptions.last { $0.open.topic == ProcessesService.processTopic })
    }

    private func sendRunning(_ data: FakeRemoteData, seq: UInt64 = 1, pid: Int32 = 42) throws {
        let snapshot = RemoteDataFixtures.processSnapshot(.running, pid: pid, process: RemoteDataFixtures.processDetail(pid: pid))
        try process(data).send(.snapshot(seq: seq, json: try RemoteDataFixtures.json(encoding: snapshot)))
    }

    @Test func remoteContentStartsConnectingAndPublishesStatus() throws {
        let data = FakeRemoteData()
        let content = content(data)
        defer { content.tearDown() }
        content.setUp(visible: true)
        #expect(content.server == server)
        #expect(content.remoteStatus == .connecting)
        #expect(content.snapshot == nil)
        try sendRunning(data)
        #expect(content.remoteStatus == .live)
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 42)
        #expect(content.snapshot?.name == "node")
    }

    @Test func remoteStatusWhileHiddenIsStillRecorded() throws {
        let data = FakeRemoteData()
        let content = content(data)
        defer { content.tearDown() }
        content.setUp(visible: false)
        let error = RemoteDataFixtures.error(.unreachable)
        try process(data).send(.interrupted(error, attempt: 1, retrying: true))
        #expect(content.remoteStatus == .interrupted(error, lastUpdated: nil))
    }

    @Test func remoteTearDownCancelsTheSubscription() throws {
        let data = FakeRemoteData()
        let content = content(data)
        content.setUp(visible: true)
        content.tearDown()
        #expect(try process(data).cancelCount == 1)
    }

    @Test func remoteGateOffNeverShowsThisMacsData() {
        let data = FakeRemoteData(gateOpen: false)
        let content = content(data, target: .pinned(getpid()))
        defer { content.tearDown() }
        content.setUp(visible: true)
        #expect(content.remoteStatus == .gateOff)
        #expect(content.snapshot == nil)
        #expect(data.subscribes.isEmpty)
    }

    @Test func openFilesMoreCountComesFromTheListing() async throws {
        let data = FakeRemoteData()
        let content = content(data)
        defer { content.tearDown() }
        content.setUp(visible: true)
        try sendRunning(data)
        let files = (0..<3).map { ProcessOpenFile(fd: Int32($0), kind: .file, path: "/f\($0)") }
        try process(data).respond = { request in
            if request.name == ProcessesService.Request.openFiles {
                return try! JSONValue(encoding: ProcessOpenFiles(files: files, totalCount: 10))
            }
            return try! JSONValue(encoding: ProcessChildren(children: [], totalCount: 4))
        }
        await content.loadOpenFiles()
        await content.loadChildProcesses()
        #expect(content.openFilesMoreCount == 7)
        #expect(content.childProcessesMoreCount == 4)
        if case .loaded(let loaded) = content.openFilesState { #expect(loaded.count == 3) } else { Issue.record("not loaded") }
    }

    @Test func moreCountsResetOnRetarget() async throws {
        let data = FakeRemoteData()
        let content = content(data)
        defer { content.tearDown() }
        content.setUp(visible: true)
        try sendRunning(data)
        try process(data).respond = { _ in try! JSONValue(encoding: ProcessOpenFiles(files: [], totalCount: 5)) }
        await content.loadOpenFiles()
        #expect(content.openFilesMoreCount == 5)
        content.retarget(to: .pinned(7))
        #expect(content.openFilesMoreCount == 0)
        #expect(content.openFilesState == .notLoaded)
    }

    @Test func watchInsteadOnAServerAfterPidReuseShowsExited() throws {
        let data = FakeRemoteData()
        let content = content(data)
        defer { content.tearDown() }
        content.setUp(visible: true)
        try sendRunning(data)
        let child = ProcessInspector.ChildProcess(id: 50, name: "npm", startSeconds: 1_849_000_000, startMicroseconds: 0)
        content.watchInstead(child: child)
        #expect(content.target == .pinned(50))
        #expect(try process(data).open.params?.decode(ProcessParams.self).startedAt == Date(timeIntervalSince1970: 1_849_000_000))
        try process(data).send(.snapshot(seq: 1, json: try RemoteDataFixtures.json(
            encoding: RemoteDataFixtures.processSnapshot(.exited, pid: 50, process: nil))))
        #expect(content.runState == .exited)
        #expect(content.snapshot == nil)
        #expect(try process(data).cancelCount == 1)
    }

    @Test func revealExecutableOnlyForThisMac() throws {
        let data = FakeRemoteData()
        let remote = content(data)
        defer { remote.tearDown() }
        remote.setUp(visible: true)
        try sendRunning(data)
        #expect(remote.snapshot?.executablePath != nil)
        #expect(remote.canRevealExecutable == false)

        let local = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil })
        defer { local.tearDown() }
        local.sampleNowForTesting()
        #expect(local.server == nil)
        #expect(local.canRevealExecutable == (local.snapshot?.executablePath != nil))
        #expect(local.remoteStatus == nil)
    }

    private func remoteTerminalPane(server: RemoteServerRef) throws -> PaneRuntime {
        let pane = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())
        _ = try #require(pane.addRemoteTab(spec))
        return pane
    }

    @Test func followableTerminalPanesForAServerAreItsRemoteTabs() throws {
        let local = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let mine = try remoteTerminalPane(server: server)
        let other = try remoteTerminalPane(server: RemoteServerRef(pin: "ff00ff00", name: "gordon"))
        let metrics = PaneRuntime(kind: .systemMetrics, isSessionSelected: false) { _ in nil }
        let panes = [local, mine, other, metrics]
        #expect(ProcessStatusPaneContent.followableTerminalPanes(panes, server: server).map(\.id) == [mine.id])
    }

    @Test func followableTerminalPanesForThisMacAreUnchanged() throws {
        let local = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let remote = try remoteTerminalPane(server: server)
        let metrics = PaneRuntime(kind: .systemMetrics, isSessionSelected: false) { _ in nil }
        #expect(ProcessStatusPaneContent.followableTerminalPanes([local, remote, metrics], server: nil).map(\.id) == [local.id, remote.id])
    }
}
