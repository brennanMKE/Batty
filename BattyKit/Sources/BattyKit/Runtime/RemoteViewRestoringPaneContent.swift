// RemoteViewRestoringPaneContent.swift

import Foundation
import Observation

/// Stands in for a view Pane that reads a server until the paired servers
/// are known: it can't subscribe before then, because the remote views gate
/// reads the paired list, and a subscription refused by a closed gate never
/// retries. Does no work and touches no network. `state` is written only by
/// `AppStateStore.resolveRestoredRemoteViews`, from the directory's
/// `replace(with:)`, and by `noteRestoredRemoteViewsWait` when its load failed.
@MainActor
@Observable
public final class RemoteViewRestoringPaneContent: PaneContentLifecycle {
    public enum State: Equatable, Sendable {
        /// The paired servers haven't loaded yet.
        case waiting
        /// They couldn't be loaded yet, and why.
        case cantLoad(String)
        /// The paired servers don't include this view's server.
        case notPaired
    }

    @ObservationIgnored let restored: HostLayoutRestorer.RestoredRemoteView
    /// Finds a Tab of the Pane's Session by id, for a Process Status that
    /// follows a remote Tab.
    @ObservationIgnored let tabLookup: (UUID) -> TabRuntime?
    public internal(set) var state: State = .waiting
    @ObservationIgnored private let controller = PaneLifecycleController()

    init(restored: HostLayoutRestorer.RestoredRemoteView, tabLookup: @escaping (UUID) -> TabRuntime?) {
        self.restored = restored
        self.tabLookup = tabLookup
    }

    public var kind: PaneContentKind { restored.record.kind }
    public var pin: String { restored.record.pin }

    public var lifecyclePhase: PaneLifecyclePhase { controller.phase }

    public func setUp(visible: Bool) {
        controller.apply(.setUp(visible: visible))
    }

    public func setVisible(_ visible: Bool) {
        controller.apply(visible ? .show : .hide)
    }

    public func tearDown() {
        controller.apply(.tearDown)
    }

    /// The live content this record reads from `server`, not yet set up.
    func makeLiveContent(
        server: RemoteServerRef,
        data: any RemoteDataSubscribing,
        capabilities: @escaping @MainActor (String) -> [String]?
    ) -> any PaneContentLifecycle {
        switch restored.spec {
        case .gitStatus(let path):
            return GitStatusPaneContent(directoryPath: path, server: server, data: data, capabilities: capabilities)
        case .processStatus(let target, _):
            return ProcessStatusPaneContent(server: server, target: target, tabLookup: tabLookup,
                                            restoredPin: restored.pinned, data: data)
        case .systemMetrics(let sort, let showsAllProcesses):
            let content = SystemMetricsPaneContent(server: server, data: data)
            content.setProcessSort(sort)
            content.setShowsAllProcesses(showsAllProcesses)
            return content
        case .logs(let settings):
            return LogsPaneContent(settings: settings, server: server, data: data, capabilities: capabilities)
        case .lmStudioDashboard, .storage, .unavailable:
            // A record of any of them is never read (`HostLayoutSnapshot.RemoteView.kinds`).
            return RemoteViewUnavailablePaneContent(kind: restored.record.kind, server: server)
        }
    }
}
