// SystemMetricsSource.swift

import Foundation

/// Where a System Metrics Pane's snapshots come from. `SystemMetricsPaneContent`
/// publishes whatever its source delivers; the source owns the producing work.
///
/// Contract (the Process Status and Git Status sources follow the same shape):
/// - `start` is called once. It stores `onSnapshot`. Unpaused, it begins
///   producing and delivers one snapshot promptly; paused, it does no work and
///   holds no resources until resumed.
/// - `setPaused(true)` stops all periodic work, and a value already in flight
///   is never delivered. `setPaused(false)` resumes with one fresh delivery.
///   Both are idempotent.
/// - `refresh()` asks for one delivery now and returns after it has been
///   delivered, or at once when paused or stopped.
/// - `stop()` is final, synchronous and idempotent. Nothing is delivered after
///   it returns.
/// - Every delivery is a main-actor call of `onSnapshot`, never made from
///   `body`, `onAppear`, geometry or focus callbacks
///   (`docs/swiftui-observation-rules.md`).
/// - `interval` is a request: a local source ticks at it, a remote one asks
///   its server for it.
/// - The delivered type is Batty's own `SystemMetricsSnapshot`; a remote
///   source maps wire types onto it.
@MainActor
public protocol SystemMetricsSource: AnyObject {
    func start(interval: Duration, paused: Bool, onSnapshot: @escaping @MainActor (SystemMetricsSnapshot) -> Void)
    func setPaused(_ paused: Bool)
    func refresh() async
    func stop()
}

/// Samples this Mac with a `SystemMetricsSampling` on an injected clock.
///
/// **Resource budget (`issues/0314.md`)**: one `Task` while unpaused, ticking at
/// the requested interval (1s, `docs/design/system-metrics-view.md` §3); zero
/// kernel handles held between ticks (`SMCThermalReader` opens and closes its
/// own `AppleSMC` connection within a single read); zero retained history. The
/// per-pid and per-core CPU delta baselines live inside the sampler, which is
/// discarded on pause/stop and rebuilt fresh on resume (§4's "discard, not
/// keep").
///
/// **The sweep runs off the main actor (#0350).** `sampleOnce()` hops onto the
/// sampler actor's executor and back. `generation` guards that gap: pausing,
/// resuming and stopping each bump it, and `refresh()` drops its result if it
/// moved while awaiting, so a stale sample never lands after a hide or on a
/// newer sampler's generation.
@MainActor
public final class LocalSystemMetricsSource: SystemMetricsSource {
    private let clock: SchedulingClock
    private let samplerFactory: () -> SystemMetricsSampling
    private var onSnapshot: (@MainActor (SystemMetricsSnapshot) -> Void)?
    private var interval: Duration = .seconds(1)
    private var isPaused = true
    private var isStopped = false
    private var sampler: SystemMetricsSampling?
    private var task: Task<Void, Never>?
    private var generation = 0

    public init(
        clock: SchedulingClock = SystemClock(),
        samplerFactory: @escaping () -> SystemMetricsSampling = { SystemMetricsSampler() }
    ) {
        self.clock = clock
        self.samplerFactory = samplerFactory
    }

    public func start(interval: Duration, paused: Bool, onSnapshot: @escaping @MainActor (SystemMetricsSnapshot) -> Void) {
        guard !isStopped else { return }
        self.onSnapshot = onSnapshot
        self.interval = interval
        isPaused = paused
        if !paused {
            resume()
        }
    }

    public func setPaused(_ paused: Bool) {
        guard !isStopped, paused != isPaused else { return }
        isPaused = paused
        if paused {
            pause()
        } else {
            resume()
        }
    }

    public func refresh() async {
        guard !isStopped, !isPaused, let sampler else { return }
        let generationAtStart = generation
        let result = await sampler.sampleOnce()
        guard !isStopped, !isPaused, generation == generationAtStart else { return }
        onSnapshot?(result)
    }

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        pause()
        onSnapshot = nil
    }

    private func resume() {
        generation += 1
        sampler = samplerFactory()
        task?.cancel()
        let clock = clock
        let interval = interval
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                await clock.sleep(for: interval)
            }
        }
    }

    private func pause() {
        generation += 1
        task?.cancel()
        task = nil
        sampler = nil
    }

    // Deliberately no `deinit` cleanup: release happens synchronously in
    // `stop()` (`docs/pane-view-lifecycle.md` §5, the #0289 lesson), and a
    // `@MainActor` class's `deinit` runs nonisolated here, so it couldn't touch
    // `task`/`sampler` anyway.
}
