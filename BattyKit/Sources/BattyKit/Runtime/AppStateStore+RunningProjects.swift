// AppStateStore+RunningProjects.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

/// The store's side of `RunningProjects`. All of it is behind
/// `FeatureFlags.projectRuns`.
extension AppStateStore {
    func makeRunningProjects() -> RunningProjects {
        let projects = RunningProjects(
            calls: { [weak self] in self?.remoteCalls ?? GatewayClient.shared },
            clock: remoteListWaitClock,
            isOpen: { [weak self] in self.map { $0.featureFlags.projectRuns && $0.remoteMenuState().isVisible } ?? false },
            servers: { [weak self] in
                guard let directory = self?.remoteServerDirectory else { return [] }
                return directory.servers.filter { !directory.localServerKeyHashes.contains($0.pin) }
            },
            capabilities: { [weak self] pin in self?.remoteServerDirectory.capabilities[pin] }
        )
        projects.onAnswer = { [weak self] _ in self?.remoteTerminalRegistry.noteRunsAnswered() }
        return projects
    }

    /// `onRefreshed` of the registry: what the new lists say about runs. The
    /// labels only decide whether to ask the server; what runs there, it says.
    func noteListedRuns(afterRefreshOf pins: [String]) {
        guard featureFlags.projectRuns else { return }
        for pin in pins {
            guard let snapshot = remoteTerminalRegistry.snapshots[pin], snapshot.status == .connected else { continue }
            runningProjects.noteListed(pin: pin, runs: Set(snapshot.terminals.filter(\.isLive).compactMap { $0.labels[ProjectRuns.runLabel] }))
        }
    }

    /// For the registry: whether a terminal without a Tab here is one of a
    /// Project that its server lists as running, so no warning is due.
    func isOfListedProject(_ terminal: TerminalInfo, pin: String) -> Bool {
        featureFlags.projectRuns && runningProjects.accounts(for: terminal.placementLabels, pin: pin)
    }
}
