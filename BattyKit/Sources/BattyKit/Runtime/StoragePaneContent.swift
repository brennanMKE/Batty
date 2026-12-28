// StoragePaneContent.swift

import Foundation
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "StoragePaneContent")

/// Model-owned content of a Storage Pane (`docs/pane-view-lifecycle.md` §5):
/// publishes what its `StorageSource` delivers, pauses it while the Pane is
/// hidden and stops it when the Pane closes.
@MainActor
@Observable
final class StoragePaneContent: PaneContentLifecycle {
    static let refreshInterval: Duration = .seconds(10)

    private(set) var snapshot: StorageSnapshot = .empty

    private let controller = PaneLifecycleController()
    @ObservationIgnored private let source: any StorageSource

    var lifecyclePhase: PaneLifecyclePhase { controller.phase }

    init(source: any StorageSource = LocalStorageSource()) {
        self.source = source
    }

    func setUp(visible: Bool) {
        let result = controller.apply(.setUp(visible: visible))
        guard case .applied(_, let to) = result else {
            logger.error("setUp: unexpected transition result \(String(describing: result), privacy: .public)")
            return
        }
        source.start(interval: Self.refreshInterval, paused: to != .active) { [weak self] snapshot in
            self?.receive(snapshot)
        }
    }

    func setVisible(_ visible: Bool) {
        switch controller.apply(visible ? .show : .hide) {
        case .applied(_, .active): source.setPaused(false)
        case .applied(_, .suspended): source.setPaused(true)
        default: break
        }
    }

    func tearDown() {
        if case .applied = controller.apply(.tearDown) {
            source.stop()
        }
    }

    /// Does nothing while the Pane is hidden or closed.
    func refreshNow() async {
        guard controller.phase == .active else { return }
        await source.refresh()
    }

    /// Volumes that didn't change aren't written again, so an idle view isn't
    /// drawn again every ten seconds. `sampledAt` alone is no change.
    private func receive(_ result: StorageSnapshot) {
        guard controller.phase == .active,
              result.volumes != snapshot.volumes || (snapshot.sampledAt == nil) != (result.sampledAt == nil) else { return }
        snapshot = result
    }
}
