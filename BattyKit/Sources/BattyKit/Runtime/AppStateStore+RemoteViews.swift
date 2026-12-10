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
    /// is refused while the gate is closed; *This Mac* is always allowed.
    /// Event-origin only (the header menu's action).
    @discardableResult
    func readFrom(
        paneID: UUID,
        source: PaneSource,
        contentFactory: @MainActor (PaneContentKind, PaneSource) -> (any PaneContentLifecycle)? = PaneRuntime.makeContent(for:source:)
    ) -> Bool {
        guard let pane = viewPane(id: paneID) else { return false }
        if case .server = source, !remoteViewsGateOpen {
            logger.notice("read from refused: gate closed pane=\(paneID, privacy: .public)")
            return false
        }
        guard pane.readFrom(source, contentFactory: contentFactory) else { return false }
        logger.info("read from pane=\(paneID, privacy: .public) kind=\(pane.kind.rawValue, privacy: .public) server=\(source.server?.logLabel ?? "this Mac", privacy: .public)")
        return true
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

    private func viewPane(id: UUID) -> PaneRuntime? {
        for window in windows {
            for session in window.sessions {
                if let pane = session.tree.allPanes.first(where: { $0.id == id && $0.kind != .terminal }) { return pane }
            }
        }
        return nil
    }
}
