// AppStateStore+ProjectAttach.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProjectAttach")

/// An attach from its request to its end.
struct PendingProjectAttach {
    var key: ProjectRunKey
    /// What the server last said of its look, for a Project that isn't saved here.
    var look: RunningProjectLook?
    /// Its server while that was still paired.
    var server: RemoteServerRef?
    var completions: [(Result<AppStateStore.ProjectOpenResult, Error>) -> Void] = []
    var openingSheet: Task<Void, Never>?
    /// The question that it waits for now.
    var work: Task<ProjectRunOutcome, Never>?
}

/// Attach (#1133): shows what runs of a Project on a server, also of one that
/// isn't saved on this Mac. All of it is behind `FeatureFlags.projectRuns`.
///
/// It must never start a Project. So nothing here is an open: no command is
/// read or approved, `ProjectRunOpener` is only looked with and doesn't leave
/// `look(_:for:on:)`, and terminals without a run aren't adopted, since that is
/// a start for the server.
extension AppStateStore {
    /// `completion` runs once. A second request for the same Project on the
    /// same server joins the first. Call from an event handler. Returns the id
    /// of the attach, or nil when it has already ended.
    @discardableResult
    func requestAttach(_ key: ProjectRunKey, completion: ((Result<ProjectOpenResult, Error>) -> Void)? = nil) -> UUID? {
        guard featureFlags.projectRuns else {
            // An end that shows nothing.
            completion?(.failure(ProjectOpenError.cancelled))
            return nil
        }
        if let id = pendingProjectAttaches.first(where: { $0.value.key == key })?.key {
            if let completion { pendingProjectAttaches[id]?.completions.append(completion) }
            return id
        }
        let id = UUID()
        pendingProjectAttaches[id] = PendingProjectAttach(
            key: key, look: runningProjects.server(key.pin)?.rows.first { $0.id == key }?.look, completions: completion.map { [$0] } ?? [])
        guard server(of: id) != nil, !focusesAttached(id) else { return nil }
        projectAttachTask = Task { await attach(id) }
        return id
    }

    /// Nothing opens. A sheet of an ordinary open has another id.
    func cancelProjectAttach(id: UUID) {
        guard let pending = pendingProjectAttaches[id] else { return }
        pending.work?.cancel()
        endAttach(id, with: .failure(ProjectOpenError.cancelled))
    }

    private func endAttach(_ id: UUID, with result: Result<ProjectOpenResult, Error>) {
        guard let pending = pendingProjectAttaches.removeValue(forKey: id) else { return }
        pending.openingSheet?.cancel()
        removeOpeningSheet(of: id)
        projectRunTurns.leave(id)
        for completion in pending.completions { completion(result) }
    }

    /// The paired server to ask. Nil ends the attach: Remote Terminals can be
    /// turned off, or the server unpaired, at any time.
    private func server(of id: UUID) -> RemoteServerRef? {
        guard let pending = pendingProjectAttaches[id] else { return nil }
        let key = pending.key
        let paired = remoteServerDirectory.servers.first { $0.pin == key.pin }
        func known() -> RemoteServerRef { paired ?? pending.server ?? RemoteServerRef(pin: key.pin, savedName: nil) }
        guard remoteTerminalsEnabled else {
            endAttach(id, with: .failure(ProjectOpenError.remoteOff(known().name)))
            return nil
        }
        guard let paired else {
            endAttach(id, on: known(), outcome: .failed(.notPaired(pin: key.pin)))
            return nil
        }
        pendingProjectAttaches[id]?.server = paired
        return paired
    }

    private func attach(_ id: UUID) async {
        guard let pending = pendingProjectAttaches[id], let server = server(of: id) else { return }
        let key = pending.key
        if remoteSignInNeeded(pin: key.pin) != nil {
            guard await signInIfAsked(on: server, stillWanted: { pendingProjectAttaches[id] != nil }) else {
                endAttach(id, with: .failure(ProjectOpenError.cancelled))
                return
            }
            guard pendingProjectAttaches[id] != nil else { return }
        }
        pendingProjectAttaches[id]?.openingSheet = openingSheet(id) { [weak self] in
            self?.pendingProjectAttaches[id].map { Self.openingTitle(self?.attachedName($0) ?? RunningProjectLook.unnamed, on: server) }
        }
        while await waitedForRunTurn(key, id) {
            guard pendingProjectAttaches[id] != nil else { return }
        }
        // The open that had the turn may have made its Session.
        guard pendingProjectAttaches[id] != nil, !focusesAttached(id) else { return }
        await waitForRunPlaces(andArrangementOf: key)
        guard self.server(of: id) != nil else { return }
        var outcome = await look(key.projectID, for: id, on: server)
        if isStillEnding(outcome, key) { outcome = .ending }
        guard self.server(of: id) != nil else { return }
        await show(outcome, in: id, on: server)
    }

    /// What runs, and nothing that could be started.
    private func look(_ projectID: UUID, for id: UUID, on server: RemoteServerRef) async -> ProjectRunOutcome {
        let task = Task { await runOpener(projectID, on: server).look() }
        pendingProjectAttaches[id]?.work = task
        let outcome = await task.value
        pendingProjectAttaches[id]?.work = nil
        return outcome
    }

    // MARK: - Showing

    private func show(_ outcome: ProjectRunOutcome, in id: UUID, on server: RemoteServerRef) async {
        guard let key = pendingProjectAttaches[id]?.key else { return }
        let (run, terminals, reason): (RunStatus?, [TerminalInfo], ProjectRunWatchReason?)
        switch outcome {
        case .running(let running): (run, terminals, reason) = (running.run, running.terminals, nil)
        // A server that lost its run. The next Open has them adopted.
        case .older(let some): (run, terminals, reason) = (nil, some, nil)
        case .watchOnly(let some, let why) where !some.isEmpty: (run, terminals, reason) = (nil, some, why)
        default:
            endAttach(id, on: server, outcome: outcome)
            return
        }
        if let snapshot = run?.snapshot {
            pendingProjectAttaches[id]?.look = RunningProjectLook(name: snapshot.name, color: snapshot.color, icon: snapshot.icon)
        }
        let device = await device(on: server)
        // Only a saved Project has folders on this Mac.
        var folders: [String: FolderPresence] = [:]
        if let saved = projectStore.project(id: key.projectID) {
            let requested = attachPlace(of: saved, on: server, folder: run?.snapshot.folder)
            let opened = Self.remoteOverride(requested, for: saved).map(saved.opening(on:)) ?? saved
            folders = await localFolders.presence(of: projectFolders(for: opened))
        }
        guard self.server(of: id) != nil, let pending = pendingProjectAttaches[id] else { return }
        // Read again: it can have been saved, changed or deleted meanwhile.
        let project = attachedProject(pending, on: server, folder: run?.snapshot.folder)
        if case .running(let running) = outcome, let back = sessionBroughtBack(by: running, key, on: server),
           let session = focusProjectSession(of: project, fromCli: false, where: { $0 === back.session }) {
            let note = back.note ?? .limitedView(notShown: .init(), watches: Self.watches(run, terminals, device: device), reason: nil, server: server.name)
            endAttach(id, with: .success(ProjectOpenResult(session: session, wasCreated: false, attached: true, note: note)))
            return
        }
        let result: RunAttachResult
        do {
            result = try attachSession(
                id: key.projectID, unsaved: project, pin: key.pin, run: run, terminals: terminals, folders: folders,
                onServer: attachPlace(of: project, on: server, folder: run?.snapshot.folder))
        } catch {
            logger.error("nothing shows project \(key.projectID, privacy: .public), which runs: \(error.localizedDescription, privacy: .public)")
            endAttach(id, with: .failure(error))
            return
        }
        switch result {
        case .opened(let session, let notShown):
            let note = ProjectRunProblem.limitedView(
                notShown: notShown, watches: Self.watches(run, terminals, device: device), reason: reason, server: server.name)
            takeOldPlaces(by: session, alive: Self.alive(run, terminals, startedHere: false))
            endAttach(id, with: .success(ProjectOpenResult(session: session, wasCreated: true, attached: true, note: note)))
        case .focused(let session, _):
            endAttach(id, with: .success(ProjectOpenResult(session: session, wasCreated: false)))
        case .nothingToShow(let notShown) where notShown.hiddenFromThisMac > 0:
            endAttach(id, with: .failure(ProjectOpenError.onServer(.hidden(project: project.name, server: server.name))))
        case .nothingToShow:
            endAttach(id, on: server, outcome: .notRunning(isLost: false))
        case .opensElsewhere:
            endAttach(id, with: .failure(ProjectOpenError.onServer(.attachNotShown(server: server.name))))
        }
    }

    private func endAttach(_ id: UUID, on server: RemoteServerRef, outcome: ProjectRunOutcome) {
        guard let pending = pendingProjectAttaches[id] else { return }
        noteSignIn(neededBy: outcome, on: server)
        switch outcome {
        case .notRunning, .noRuns: runningProjects.remove(pending.key)
        default: break
        }
        let isSaved = projectStore.project(id: pending.key.projectID) != nil
        let problem = ProjectRunProblem.ofAttach(outcome, project: attachedName(pending), server: server.name, isSaved: isSaved)
        endAttach(id, with: .failure(problem.map(ProjectOpenError.onServer) ?? .cancelled))
    }

    /// Ends the attach with the Session that shows the Project on that server
    /// already, if something runs in it.
    private func focusesAttached(_ id: UUID) -> Bool {
        guard let pending = pendingProjectAttaches[id], let server = remoteServerDirectory.servers.first(where: { $0.pin == pending.key.pin }) else { return false }
        let project = attachedProject(pending, on: server, folder: nil)
        guard let session = focusProjectSession(of: project, fromCli: false, where: showsRunning(project, on: server)) else { return false }
        endAttach(id, with: .success(ProjectOpenResult(session: session, wasCreated: false)))
        return true
    }

    /// The open Session that an attach to `key` comes back to, if there is one.
    /// `look` is what the server said of a Project that isn't saved here.
    func attachedSession(_ key: ProjectRunKey, look: RunningProjectLook) -> SessionRuntime? {
        guard let server = remoteServerDirectory.servers.first(where: { $0.pin == key.pin }) else { return nil }
        let project = projectStore.project(id: key.projectID) ?? look.project(id: key.projectID, on: server, folder: nil)
        return windows.lazy.flatMap(\.sessions).first(where: showsRunning(project, on: server))
    }

    private func showsRunning(_ project: Project, on server: RemoteServerRef) -> (SessionRuntime) -> Bool {
        let opened = Self.remoteOverride(attachPlace(of: project, on: server, folder: nil), for: project).map(project.opening(on:)) ?? project
        return { Self.isFocusable($0, projectID: project.id, onServerPin: server.pin) && !self.showsNothingThatRuns($0, of: opened) }
    }

    // MARK: - The Project

    private func attachedName(_ pending: PendingProjectAttach) -> String {
        projectStore.project(id: pending.key.projectID)?.name ?? pending.look?.name ?? RunningProjectLook.unnamed
    }

    /// The saved one, else one that only stands for what runs.
    private func attachedProject(_ pending: PendingProjectAttach, on server: RemoteServerRef, folder: String?) -> Project {
        projectStore.project(id: pending.key.projectID)
            ?? (pending.look ?? RunningProjectLook(name: "", color: nil, icon: nil)).project(id: pending.key.projectID, on: server, folder: folder)
    }

    /// The saved Project as it opens on `server`.
    func savedProject(_ key: ProjectRunKey, on server: RemoteServerRef) -> Project? {
        projectStore.project(id: key.projectID).map { $0.opening(on: attachPlace(of: $0, on: server, folder: nil)) }
    }

    /// Where `project` opens on `server`. `folder`, where it runs there, counts
    /// only when it has none of its own.
    func attachPlace(of project: Project, on server: RemoteServerRef, folder: String?) -> ProjectRemote {
        if let remote = project.remote, remote.serverKeyHash == server.pin { return remote }
        if project.hasLocalFolder { return ProjectServerChoice.remote(for: project, on: server) }
        let root = folder.flatMap { ProjectValidator.isRemoteFolderShape($0) ? $0 : nil } ?? "~"
        return ProjectRemote(serverKeyHash: server.pin, serverName: server.name, rootPath: root)
    }
}
