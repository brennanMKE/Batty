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
    /// `onListed` passes false for `repeatsUnanswered` (`RunningProjects.noteListed`).
    func noteListedRuns(afterRefreshOf pins: [String], repeatsUnanswered: Bool = true) {
        guard featureFlags.projectRuns else { return }
        for pin in pins {
            guard let snapshot = remoteTerminalRegistry.snapshots[pin], snapshot.status == .connected else { continue }
            runningProjects.noteListed(pin: pin, runs: Set(snapshot.terminals.filter(\.isLive).compactMap { $0.labels[ProjectRuns.runLabel] }),
                                       repeatsUnanswered: repeatsUnanswered)
        }
    }

    /// What File › Attach Project and the Command Palette list, by name, with
    /// this Mac's look for a saved Project. From the servers' last answers:
    /// nothing is asked. One that is being ended can't be attached.
    func runningProjectItems() -> [RunningProjectItem] {
        guard featureFlags.projectRuns, remoteMenuState().isVisible else { return [] }
        return RunningProjectItem.sorted(remoteServerDirectory.servers.flatMap { server in
            (runningProjects.server(server.pin)?.rows ?? []).filter { !$0.isEnding }.map { row in
                let saved = projectStore.project(id: row.id.projectID)
                return RunningProjectItem(
                    id: row.id, name: saved?.name ?? row.name,
                    systemImage: ProjectAppearance.systemName(symbol: saved?.symbol ?? row.look.symbol, customName: saved == nil ? row.look.customSymbolName : saved?.customSymbolName),
                    server: server.name, isOpen: attachedSession(row.id, look: row.look) != nil)
            }
        })
    }

    /// The Open Project picker's servers, by name as the directory has them. Reads the last answers and
    /// asks nothing. None with the flag off.
    func projectPickerServers() -> [ProjectPickerServer] {
        guard featureFlags.projectRuns, remoteMenuState().isVisible else { return [] }
        return remoteServerDirectory.servers.compactMap { server in
            guard let last = runningProjects.server(server.pin) else { return nil }
            return ProjectPickerServer(
                pin: server.pin, name: server.name, status: last.status, rows: last.rows,
                openHere: Set(last.rows.filter { attachedSession($0.id, look: $0.look) != nil }.map(\.id)), hadRuns: runningProjects.hadRuns(server.pin),
                mayEnd: mayEndProjects(on: server.pin))
        }
    }

    /// For the picker's `.task`, which ends it with the sheet. Open Project on
    /// Remote… shows no running Project, so nothing is asked for it.
    func askForRunningProjects(for window: WindowRuntime) async {
        guard featureFlags.projectRuns, !window.projectPickerOnServer else { return }
        await runningProjects.refreshWhileOpen()
    }

    /// Sign In… in the picker: the page, then what runs there, if the picker is
    /// still up. Call from the button's action.
    func signInForRunningProjects(pin: String) {
        guard featureFlags.projectRuns, let server = remoteServerDirectory.servers.first(where: { $0.pin == pin }) else { return }
        remoteSignInTask = Task { [weak self] () -> Bool in
            guard let self, await signInToRemoteServer(server, recent: false) else { return false }
            // An answer from before the sign-in won't do.
            _ = await runningProjects.question(pin)?.value
            guard windows.contains(where: \.projectPickerShown), remoteServerDirectory.servers.contains(where: { $0.pin == pin }) else { return true }
            _ = await runningProjects.ask(pin).value
            return true
        }
    }

    /// For the registry: whether a terminal without a Tab here is one of a
    /// Project that its server lists as running, so no warning is due.
    func isOfListedProject(_ terminal: TerminalInfo, pin: String) -> Bool {
        featureFlags.projectRuns && runningProjects.accounts(for: terminal.placementLabels, pin: pin)
    }
}
