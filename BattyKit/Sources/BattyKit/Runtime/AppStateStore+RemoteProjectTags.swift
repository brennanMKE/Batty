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
        let calls = remoteCalls
        let client = belfryClientName
        let label = projectID.uuidString.lowercased()
        let remove = oldTags.filter { !newTags.contains($0) }
        let previous = remoteProjectRetagTask
        let task = Task { @MainActor in
            await previous?.value
            await withTaskGroup(of: Void.self) { group in
                for server in servers {
                    group.addTask {
                        await Self.retagProjectTerminals(on: server, calls: calls, client: client, label: label, add: newTags, remove: remove)
                    }
                }
            }
        }
        remoteProjectRetagTask = task
        return task
    }

    private nonisolated static func retagProjectTerminals(on server: RemoteServerRef, calls: any GatewayCalling, client: String, label: String,
                                                          add: [String], remove: [String]) async {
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
            let needsChange = remove.contains(where: terminal.tags.contains) || add.contains { !terminal.tags.contains($0) }
            guard needsChange else { continue }
            do {
                _ = try await calls.call(.updateTags(target, id: terminal.id, add: add, remove: remove))
                logger.info("project retag: \(terminal.id, privacy: .public) on \(server.logLabel, privacy: .public)")
            } catch {
                logger.notice("project retag: updateTags \(terminal.id, privacy: .public) on \(server.logLabel, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
        }
    }
}
