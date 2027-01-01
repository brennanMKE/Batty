// SystemMetricsPaneContent.swift

import Foundation
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "SystemMetricsPaneContent")

/// Model-owned content for a `.systemMetrics` `PaneRuntime`
/// (`docs/pane-view-lifecycle.md` §5 — hung off the pane, addressable by
/// its owner, never re-created by SwiftUI view churn). Conforms to
/// `PaneContentLifecycle` (#0303): a hidden pane pauses its source; a closed
/// pane's teardown stops it synchronously; nothing here depends on
/// `deinit`/ARC timing.
///
/// Publishes what an injected `SystemMetricsSource` delivers,
/// `LocalSystemMetricsSource` by default (see it for the resource budget and
/// the off-main sweep). With a `server`, a `RemoteSystemMetricsSource` feeds
/// it and `remoteStatus` reports the connection.
@MainActor
@Observable
public final class SystemMetricsPaneContent: PaneContentLifecycle, RemoteViewStatusReporting {
    public static let sampleInterval: Duration = .seconds(1)

    public private(set) var snapshot: SystemMetricsSnapshot = .empty

    /// The process list's sort. Owned here rather than by the view so it
    /// survives hide/show and so a tick sorts once instead of every `body`.
    public private(set) var processSort: ProcessRowSort = .default

    /// Whether the list shows all processes instead of the top ones. Owned
    /// here for the same reasons as `processSort`.
    public private(set) var showsAllProcesses = false

    /// The rows the list shows: the top ones of `snapshot.processes`, or all,
    /// in `processSort` order. Recomputed on each tick and on each change of
    /// the sort or of `showsAllProcesses`.
    public private(set) var sortedProcesses: [ProcessRow] = []

    /// The server this Pane reads; nil for this Mac.
    public let server: RemoteServerRef?

    /// Nil for this Mac. Written from `setUp` (model construction) and from
    /// gateway events, never from view code. Recorded while hidden too: it is
    /// still true when the Pane is shown again.
    public private(set) var remoteStatus: RemoteViewStatus?
    /// The server's process list state, nil for this Mac. Written like
    /// `remoteStatus`, from gateway events only.
    public private(set) var remoteProcessList: RemoteProcessListStatus?

    private let controller = PaneLifecycleController()
    @ObservationIgnored private let source: any SystemMetricsSource

    public var lifecyclePhase: PaneLifecyclePhase { controller.phase }

    public init(source: any SystemMetricsSource, server: RemoteServerRef? = nil) {
        self.source = source
        self.server = server
        if let remote = source as? RemoteSystemMetricsSource {
            remote.onStatus = { [weak self] status in self?.receive(status: status) }
            remote.onProcessList = { [weak self] status in self?.receive(processList: status) }
        }
    }

    public convenience init(server: RemoteServerRef, data: any RemoteDataSubscribing = GatewayRemoteData.shared,
                            now: @escaping () -> Date = Date.init) {
        self.init(source: RemoteSystemMetricsSource(server: server, data: data, now: now), server: server)
    }

    public convenience init(clock: SchedulingClock = SystemClock()) {
        self.init(source: LocalSystemMetricsSource(clock: clock))
    }

    public func setUp(visible: Bool) {
        let result = controller.apply(.setUp(visible: visible))
        guard case .applied(_, let to) = result else {
            logger.error("setUp: unexpected transition result \(String(describing: result), privacy: .public)")
            return
        }
        source.start(interval: Self.sampleInterval, paused: to != .active) { [weak self] snapshot in
            self?.receive(snapshot)
        }
    }

    public func setVisible(_ visible: Bool) {
        let result = controller.apply(visible ? .show : .hide)
        switch result {
        case .applied(_, .active):
            source.setPaused(false)
        case .applied(_, .suspended):
            source.setPaused(true)
        default:
            break
        }
    }

    public func tearDown() {
        let result = controller.apply(.tearDown)
        if case .applied = result {
            source.stop()
        }
    }

    /// Manual refresh affordance (`docs/design/system-metrics-view.md`
    /// §7's header refresh button). A no-op while suspended/torn-down.
    public func refreshNow() async {
        await performTick()
    }

    /// Called from the process list's column header buttons.
    public func setProcessSort(_ sort: ProcessRowSort) {
        guard sort != processSort else { return }
        processSort = sort
        sortedProcesses = shownProcesses(of: snapshot)
    }

    /// Called from the process list's Show All / Show Top button.
    public func setShowsAllProcesses(_ showsAll: Bool) {
        guard showsAll != showsAllProcesses else { return }
        showsAllProcesses = showsAll
        sortedProcesses = shownProcesses(of: snapshot)
    }

    /// One delivery from the source now. Guarded on `.active` so a stray
    /// call while suspended or torn down does no work
    /// (`docs/pane-view-lifecycle.md` §4). The stale-result guard lives in
    /// the source. Not private: unit tests drive this instead of the real
    /// 1-second timer.
    func performTick() async {
        guard controller.phase == .active else { return }
        await source.refresh()
    }

    private func receive(_ result: SystemMetricsSnapshot) {
        guard controller.phase == .active else { return }
        snapshot = result
        sortedProcesses = shownProcesses(of: result)
    }

    /// The core count comes with the rows, in the same snapshot, so a server's
    /// list never gets its length from this Mac's cores.
    private func shownProcesses(of snapshot: SystemMetricsSnapshot) -> [ProcessRow] {
        processSort.shown(snapshot.processes, count: snapshot.cpu.topProcessCount, all: showsAllProcesses)
    }

    private func receive(status: RemoteViewStatus) {
        guard controller.phase != .tornDown, status != remoteStatus else { return }
        remoteStatus = status
    }

    private func receive(processList status: RemoteProcessListStatus) {
        guard controller.phase != .tornDown, status != remoteProcessList else { return }
        remoteProcessList = status
    }

    // Deliberately no `deinit`-based cleanup: the #0289 lesson this
    // codebase already carries forward (`docs/pane-view-lifecycle.md` §5)
    // is that release must happen synchronously inside `tearDown()`, not
    // be deferred to ARC. `WindowRuntime.closePane` calling
    // `pane.content?.tearDown()` is the only release path.
}
