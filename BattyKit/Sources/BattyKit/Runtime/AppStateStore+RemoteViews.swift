// AppStateStore+RemoteViews.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RemoteViews")

/// Why `pane split --server` was refused; `message` is what the CLI prints.
struct ViewServerRefusal: Error, Equatable {
    let message: String
}

extension AppStateStore {
    /// The remote views gate: both flags, the opt-in and a paired server.
    var remoteViewsGateOpen: Bool {
        SettingsPreference.remoteViewsEnabled(flags: featureFlags, defaults: preferences, hasPairedServer: !remoteServerDirectory.servers.isEmpty)
    }

    /// Read from: switches a view Pane to `source` in place. A server source
    /// is refused while the gate is closed; *This Mac* is always allowed. A
    /// dev server's Process Status Pane is always refused. With no
    /// `contentFactory`, a Process Status follows `source`'s most recent
    /// terminal in its Session (`SplitTree.switchedProcessStatusContent(to:)`).
    /// Event-origin only (the header menu's action).
    @discardableResult
    func readFrom(
        paneID: UUID,
        source: PaneSource,
        contentFactory: (@MainActor (PaneContentKind, PaneSource) -> (any PaneContentLifecycle)?)? = nil
    ) -> Bool {
        guard let (pane, tree) = viewPane(id: paneID) else { return false }
        if case .server = source, !remoteViewsGateOpen {
            logger.notice("read from refused: gate closed pane=\(paneID, privacy: .public)")
            return false
        }
        if pane.kind == .processStatus, isDevServerProcessStatusPane(paneID) {
            logger.notice("read from refused: dev server process status pane=\(paneID, privacy: .public)")
            return false
        }
        // A Logs Pane keeps its predicate and level; its rows came from the other machine.
        let logsSettings = (pane.content as? LogsPaneContent)?.settings
        let factory: @MainActor (PaneContentKind, PaneSource) -> (any PaneContentLifecycle)? = contentFactory ?? { kind, newSource in
            switch kind {
            case .processStatus:
                return tree.switchedProcessStatusContent(to: newSource)
            case .logs:
                return LogsPaneContent.switched(settings: logsSettings, to: newSource)
            default:
                return PaneRuntime.makeContent(for: kind, source: newSource)
            }
        }
        guard pane.readFrom(source, contentFactory: factory) else { return false }
        let target: String
        if pane.kind == .processStatus {
            target = (pane.content as? ProcessStatusPaneContent)?.target == nil ? " target=none" : " target=tab"
        } else {
            target = ""
        }
        logger.info("read from pane=\(paneID, privacy: .public) kind=\(pane.kind.rawValue, privacy: .public) server=\(source.server?.logLabel ?? "this Mac", privacy: .public)\(target, privacy: .public)")
        return true
    }

    /// A dev server's Process Status Pane watches a local pid, so Read from
    /// never offers it a switch.
    func isDevServerProcessStatusPane(_ paneID: UUID) -> Bool {
        servers.entries.contains { $0.processStatusPaneID == paneID }
    }

    /// The paired server `pane split --server` names, or the message the CLI
    /// prints. Nothing is created on a failure.
    func resolveViewServer(named typed: String) async -> Result<RemoteServerRef, ViewServerRefusal> {
        guard featureFlags.remoteViews, featureFlags.remoteTerminals else {
            return .failure(ViewServerRefusal(message: "--server isn't available in this build"))
        }
        guard remoteTerminalsEnabled else {
            return .failure(ViewServerRefusal(message: "Remote Terminals is off; turn it on in Settings › Advanced › Remote Terminals (Preview)"))
        }
        // A CLI call right after launch can land before the list has loaded.
        if remoteServerDirectory.servers.isEmpty {
            await remoteServerDirectory.reload()
        }
        return RemoteViewServerMatch.resolve(typed, servers: remoteServerDirectory.servers, hostnames: remoteServerDirectory.hostnames).mapError { ViewServerRefusal(message: $0.message) }
    }

    private func viewPane(id: UUID) -> (PaneRuntime, SplitTree)? {
        for window in windows {
            for session in window.sessions {
                if let pane = session.tree.allPanes.first(where: { $0.id == id && $0.kind != .terminal }) { return (pane, session.tree) }
            }
        }
        return nil
    }
}
