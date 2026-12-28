// AppStateStore+RemoteViews.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RemoteViews")

/// Why `pane split --server` was refused; `message` is what the CLI prints.
struct ViewServerRefusal: Error, Equatable {
    let message: String
}

/// Whether the view Panes of a Project that opens on a server read it.
enum ProjectViewsGate: Equatable {
    /// They read this Mac.
    case closed
    /// The paired servers haven't loaded; the views wait for them.
    case waiting
    case open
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
        // A Logs Pane keeps its predicate and level; its rows came from the other machine. Not a
        // predicate that a server's program chose: it would run on a computer it wasn't meant for.
        var logsSettings = (pane.content as? LogsPaneContent)?.settings
        if let chosen = pane.programPredicate, logsSettings?.predicate == chosen { logsSettings = nil }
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
        pane.programPredicate = nil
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
        switch await loadedPairedServers() {
        case .failure(let refusal):
            return .failure(ViewServerRefusal(message: refusal.message))
        case .success(let servers):
            return RemoteViewServerMatch.resolve(typed, servers: servers, hostnames: remoteServerDirectory.hostnames).mapError { ViewServerRefusal(message: $0.message) }
        }
    }

    /// The paired servers couldn't be loaded, so the restored view Panes that wait for them say
    /// why. They go on once the list loads. Event-origin only.
    func noteRestoredRemoteViewsWait(_ problem: RemoteServersLoadProblem) {
        let state = RemoteViewRestoringPaneContent.State.cantLoad(problem.viewMessage)
        for pane in windows.flatMap(\.sessions).flatMap(\.tree.allPanes) {
            guard let restoring = pane.content as? RemoteViewRestoringPaneContent, restoring.state != state else { continue }
            restoring.state = state
        }
    }

    /// Gives every restored view Pane still waiting on its server
    /// (`RemoteViewRestoringPaneContent`) its live content once `servers`
    /// lists that server and the gate is open, or the not-paired state when
    /// they don't. Nothing subscribes before this. Event-origin only: the
    /// directory's `replace(with:)`, or installing the hook after it loaded.
    func resolveRestoredRemoteViews(_ servers: [RemoteServerRef]) {
        let byPin = Dictionary(servers.map { ($0.pin, $0) }, uniquingKeysWith: { first, _ in first })
        let gateOpen = SettingsPreference.remoteViewsEnabled(flags: featureFlags, defaults: preferences, hasPairedServer: !servers.isEmpty)
        let directory = remoteServerDirectory
        let data = remoteViewData
        for pane in windows.flatMap(\.sessions).flatMap(\.tree.allPanes) {
            guard let restoring = pane.content as? RemoteViewRestoringPaneContent else { continue }
            guard let server = byPin[restoring.pin] else {
                if restoring.state != .notPaired {
                    restoring.state = .notPaired
                    logger.notice("restored remote \(restoring.kind.rawValue, privacy: .public) pane=\(pane.id, privacy: .public) on \(restoring.pin.prefix(8), privacy: .public): not paired")
                }
                continue
            }
            // Turned off since launch: keep waiting, touch nothing.
            guard gateOpen else { continue }
            pane.resolveRestoredSource(server) { restoring in
                restoring.makeLiveContent(server: server, data: data, capabilities: { [weak directory] pin in directory?.capabilities[pin] })
            }
            logger.notice("restored remote \(restoring.kind.rawValue, privacy: .public) pane=\(pane.id, privacy: .public) reads \(server.logLabel, privacy: .public)")
        }
    }

    /// Right after launch the paired servers haven't loaded, and
    /// `remoteViewsGateOpen` reads that empty list as closed; with the flags
    /// and the opt-in on, that is `waiting`.
    var projectViewsGate: ProjectViewsGate {
        if remoteViewsGateOpen { return .open }
        let mayOpen = SettingsPreference.remoteViewsEnabled(flags: featureFlags, defaults: preferences, hasPairedServer: true)
        return mayOpen && !remoteServerDirectory.hasLoaded ? .waiting : .closed
    }

    /// Whether a Project that opens on a server has its view Panes read that
    /// server, by the rule opening it uses.
    var projectViewsReadServers: Bool { projectViewsGate != .closed }

    /// Whether the server with this pin is certainly another computer than
    /// this Mac: paired, and not this Mac's own Belfry. False when that can't
    /// be told, and it never depends on a folder found here.
    func isAnotherServer(pin: String) -> Bool {
        let directory = remoteServerDirectory
        return directory.hasLoaded && directory.servers.contains { $0.pin == pin } && !directory.localServerKeyHashes.contains(pin)
    }

    /// The server a Project's view Panes read when it opens on `target`: its
    /// server unless `projectViewsGate` is closed. While that is waiting, the
    /// views wait for the list (`resolveRestoredRemoteViews`) instead of
    /// reading this Mac. Nil otherwise, so the views are built as on this Mac.
    func projectRemoteViews(for target: ProjectOpenTarget) -> ProjectTreeBuilder.RemoteViews? {
        guard case .remote(let server, _, _) = target else {
            logger.info("openProject: views=local reason=target")
            return nil
        }
        let gate = projectViewsGate
        guard gate != .closed else {
            logger.info("openProject: views=local reason=gate")
            return nil
        }
        let directory = remoteServerDirectory
        let waits = gate == .waiting
        logger.info("openProject: views server=\(server.logLabel, privacy: .public) waiting=\(waits, privacy: .public)")
        return ProjectTreeBuilder.RemoteViews(
            server: server, waitsForServers: waits, data: remoteViewData,
            capabilities: { [weak directory] pin in directory?.capabilities[pin] })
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
