// AppStateStore+ProjectOnServer.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProjectOnServer")

enum ProjectOnServerOutcome: Equatable {
    case opening(RemoteServerRef)
    /// The server needs a recent sign-in first; the open runs after it.
    case signingIn
    /// Several servers can create: the selector sheet shows.
    case choosing
    /// The gate is open but no server lets this Mac create, or the Project is unknown.
    case unavailable
    case gateClosed
}

extension AppStateStore {
    /// The paired servers an Open on Server can use, in the order they were paired.
    func projectOnServerServers() -> [RemoteServerRef] {
        let state = remoteMenuState()
        guard state.isVisible else { return [] }
        return RemoteTerminalsMenu.createServers(state.servers, denied: state.denied)
    }

    /// Open on Remote: opens Project `id` on the one server that can create,
    /// or shows the selector in `window` (nil: the default target window)
    /// when there are several, with the one it was opened on last preselected. Call from user-event handlers.
    @discardableResult
    func openProjectOnServer(id: UUID, in window: WindowRuntime? = nil) -> ProjectOnServerOutcome {
        guard remoteMenuState().isVisible else { return .gateClosed }
        guard let project = projectStore.project(id: id) else { return .unavailable }
        let choice = ProjectServerChoice.choose(
            creatable: projectOnServerServers(),
            projectPin: project.lastHostPin,
            defaultPin: RemoteCreateMemory.defaultServerPin(preferences),
            lastUsedPin: RemoteCreateMemory.lastServerPin(preferences)
        )
        switch choice {
        case .unavailable:
            return .unavailable
        case .open(let server):
            return openProjectOnServer(id: id, server: server)
        case .choose(let servers, let pin):
            guard let target = window ?? defaultTargetWindow() else { return .unavailable }
            if target.remoteSheet == nil { sheetOpens(on: target.id) }
            target.remoteSheet = .openProjectOnServer(projectID: id, servers: servers, preselectedPin: pin)
            return .choosing
        }
    }

    /// Opens Project `id` on `server`, signing in first when
    /// the server needs it. The saved Project is not changed.
    @discardableResult
    func openProjectOnServer(id: UUID, server: RemoteServerRef) -> ProjectOnServerOutcome {
        guard remoteMenuState().isVisible else { return .gateClosed }
        guard let project = projectStore.project(id: id) else { return .unavailable }
        if remoteSignInNeeded(pin: server.pin) != nil {
            signInThen(server: server) { store in
                _ = store.openProjectOnServer(id: id, server: server)
            }
            return .signingIn
        }
        logger.notice("open project \(id, privacy: .public) on \(server.logLabel, privacy: .public)")
        ProjectOpenPresenter.open(
            id: id, mode: .focusExistingOrOpen,
            onServer: ProjectServerChoice.remote(for: project, on: server), in: self)
        return .opening(server)
    }
}
