// AppStateStore+RemoteProjectTags.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RemoteProjectTags")

extension AppStateStore {
    /// After a Project rename, swaps the `project.<slug>` tag on the running
    /// terminals this app started for it, on every paired server that offers
    /// `terminals.tags`. Best effort: failures are logged and skipped. Nil when
    /// the slug is unchanged, Remote Terminals is off, or nothing is paired.
    @discardableResult
    func retagRemoteProjectTerminals(projectID: UUID, from oldName: String, to newName: String) -> Task<Void, Never>? {
        let oldTags = BelfryTerminalTags.project(named: oldName)
        let newTags = BelfryTerminalTags.project(named: newName)
        guard oldTags != newTags, featureFlags.remoteTerminals, remoteTerminalsEnabled else { return nil }
        let servers = remoteServerDirectory.servers
        guard !servers.isEmpty else { return nil }
        let remove = oldTags.filter { !newTags.contains($0) }
        return retagProjectTerminals(projectID: projectID, on: servers) { _, terminal in
            let needsChange = remove.contains(where: terminal.tags.contains) || newTags.contains { !terminal.tags.contains($0) }
            return needsChange ? (newTags, remove) : nil
        }
    }

    /// Which saved Tab each Tab of `session` is. A Tab that doesn't know, as
    /// in a Session restored from before Tabs had ids, goes by its terminal.
    func savedTabs(of session: SessionRuntime) -> SessionSavedTabs {
        var saved = SessionSavedTabs(session)
        guard let projectID = session.projectID, let layout = projectStore.project(id: projectID)?.layout else { return saved }
        let savedIDs = Set(layout.tabIDs)
        for tab in session.tree.allPanes.flatMap(\.tabs) where saved.ids[tab.id] == nil {
            guard let remote = tab.remote, let terminalID = remote.terminalID else { continue }
            let pin = remote.server.pin
            let id = remoteTerminalRegistry.listed(pin: pin, terminalID: terminalID) == nil
                ? remoteProjectTabMemory.tabID(pin: pin, terminalID: terminalID)
                : savedProjectTab(pin: pin, terminalID: terminalID, listed: nil).flatMap { $0.projectID == projectID ? $0.tabID : nil }
            if let id, savedIDs.contains(id) { saved.claim(id, for: tab.id) }
        }
        let listed = remoteTerminalRegistry.snapshots.flatMap { pin, snapshot in
            snapshot.terminals.compactMap { savedProjectTab(pin: pin, terminalID: $0.id, listed: $0)?.tabID }
        }
        saved.taken = savedIDs.intersection(remoteProjectTabMemory.tabIDs.union(listed)).subtracting(saved.ids.values)
        return saved
    }

    /// After a save, records which saved Tab each live Tab of `source` now
    /// is: on the Tab, in this Mac's memory, and as the tag of a running
    /// terminal this app started for the Project. A Tab whose create is still
    /// in flight is recorded once its terminal is known.
    func noteSavedTabs(of source: ProjectSessionSource, in session: SessionRuntime, project: Project) {
        let live = Dictionary(session.tree.allPanes.flatMap(\.tabs).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var known: [RemoteServerRef: [String: UUID]] = [:]
        for tabID in project.layout.tabIDs {
            guard let tab = source.liveTabs[tabID].flatMap({ live[$0] }) else { continue }
            tab.projectTab = ProjectTabRef(projectID: project.id, tabID: tabID)
            guard let remote = tab.remote else { continue }
            let server = remote.server
            if let terminalID = remote.terminalID {
                remoteProjectTabMemory.remember(tabID, pin: server.pin, terminalID: terminalID)
                known[server, default: [:]][terminalID] = tabID
            } else if !remote.hasStoppedOrEnded {
                _ = remote.whenTerminalIDKnown { [weak self, weak tab] terminalID in
                    // Read when it runs: a later save may have changed it.
                    guard let self, let terminalID, let saved = tab?.projectTab, saved.projectID == project.id else { return }
                    let tabID = saved.tabID
                    remoteProjectTabMemory.remember(tabID, pin: server.pin, terminalID: terminalID)
                    tagSavedTabs([server: [terminalID: tabID]], projectID: project.id, after: [])
                }
            }
        }
        let matching = live.values.compactMap { $0.remoteBridge?.pendingTabTagUpdate }
        tagSavedTabs(known, projectID: project.id, after: matching)
    }

    private func tagSavedTabs(_ terminals: [RemoteServerRef: [String: UUID]], projectID: UUID, after earlier: [Task<Void, Never>]) {
        guard !terminals.isEmpty, featureFlags.remoteTerminals, remoteTerminalsEnabled else { return }
        retagProjectTerminals(projectID: projectID, on: Array(terminals.keys), after: earlier) { server, terminal in
            terminals[server]?[terminal.id].flatMap { BelfryTerminalTags.tabChange(from: terminal.tags, to: $0) }
        }
    }

    typealias RetagChange = @Sendable (RemoteServerRef, TerminalInfo) -> (add: [String], remove: [String])?

    /// One pass over the Project's running terminals that this app started,
    /// after the pass before it.
    @discardableResult
    private func retagProjectTerminals(projectID: UUID, on servers: [RemoteServerRef], after earlier: [Task<Void, Never>] = [],
                                       change: @escaping RetagChange) -> Task<Void, Never> {
        let calls = remoteCalls
        let client = belfryClientName
        let label = projectID.uuidString.lowercased()
        let previous = remoteProjectRetagTask
        let task = Task { @MainActor in
            await previous?.value
            for task in earlier { await task.value }
            await withTaskGroup(of: Void.self) { group in
                for server in servers {
                    group.addTask {
                        await Self.retagProjectTerminals(on: server, calls: calls, client: client, label: label, change: change)
                    }
                }
            }
        }
        remoteProjectRetagTask = task
        return task
    }

    private nonisolated static func retagProjectTerminals(on server: RemoteServerRef, calls: any GatewayCalling, client: String, label: String,
                                                          change: RetagChange) async {
        let target = server.target
        do {
            guard case .info(let info) = try await calls.call(.info(target)), info.offers(ServerCapability.terminalTags) else {
                logger.info("project retag: \(server.logLabel, privacy: .public) lacks terminals.tags")
                return
            }
        } catch {
            logger.notice("project retag: info on \(server.logLabel, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return
        }
        let keyHash: String
        switch await RemoteTerminalQuery.device(calls, target) {
        case .failure(let error):
            logger.notice("project retag: device on \(server.logLabel, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return
        case .success(let device):
            keyHash = device.keyHash
        }
        let terminals: [TerminalInfo]
        do {
            guard case .terminals(let list) = try await calls.call(.terminals(target, labels: [ProjectSlotRequest.projectLabel: label])) else { return }
            terminals = list
        } catch {
            logger.notice("project retag: terminals on \(server.logLabel, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return
        }
        for terminal in terminals where terminal.state == .running && RemoteTerminalOwnership.isOwn(terminal, myKeyHash: keyHash, myClient: client) {
            guard let (add, remove) = change(server, terminal) else { continue }
            do {
                _ = try await calls.call(.updateTags(target, id: terminal.id, add: add, remove: remove))
                logger.info("project retag: \(terminal.id, privacy: .public) on \(server.logLabel, privacy: .public)")
            } catch {
                logger.notice("project retag: updateTags \(terminal.id, privacy: .public) on \(server.logLabel, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
        }
    }
}
