// AppStateStore+ProjectStartup.swift

import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProjectStartup")

public struct ProjectStartupTrustRequest: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let projectID: UUID
    public let projectName: String
    public let commandsHash: String
    public let rows: [ProjectStartupCommandRow]
    /// False for an Open on Server: the sheet offers no "Don't ask again".
    public var canRemember: Bool = true
    /// The one-off server's name for an Open on Server, else nil.
    public var serverName: String? = nil
}

struct PendingStartupOpen {
    var projectID: UUID
    var commandsHash: String
    var mode: AppStateStore.ProjectOpenMode
    /// The server as requested, before `remoteOverride` normalizes it, so a
    /// re-ask and the open keep the focus rule for the requested server.
    var requestedServer: ProjectRemote?
    var fromCli: Bool
    var contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)?
    var completion: ((Result<AppStateStore.ProjectOpenResult, Error>) -> Void)?
}

extension AppStateStore {
    /// Opens a Project the way a user-facing entry point does: applies the
    /// startup-command policy (`ProjectStartupTrust`), asking first when the
    /// command set is new or has changed. `completion` runs once, when the
    /// Session exists or the open failed; if the user answers the sheet it
    /// runs after that answer, and with `ProjectOpenError.cancelled` if they
    /// dismiss it. Focusing a Project that is already open never prompts and
    /// never runs commands. A Project that opens on this Mac and names no
    /// folder here fails with `ProjectOpenError.noLocalFolder` before anything
    /// is asked: the folder is part of what an approval covers.
    ///
    /// Call from an event handler (menu, palette, sheet button, XPC
    /// request), never from `body`/`onAppear`: it appends to
    /// `WindowRuntime.pendingStartupTrusts`, which presents the sheet.
    ///
    /// Returns the id of the trust request when the sheet was queued (pass it
    /// to `cancelStartupTrust(requestID:)` to withdraw it), nil when the open
    /// resolved without one. `fromCli` marks the watch events as driven by a
    /// `batty` call. `onServer` opens on that server this one time; the
    /// commands are checked against the Project as it opens there, and that
    /// approval is never remembered.
    @discardableResult
    public func requestOpenProject(
        id projectID: UUID,
        mode: ProjectOpenMode = .focusExistingOrOpen,
        onServer requested: ProjectRemote? = nil,
        contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)? = nil,
        fromCli: Bool = false,
        completion: ((Result<ProjectOpenResult, Error>) -> Void)? = nil
    ) -> UUID? {
        let projectStore = self.projectStore
        guard let project = projectStore.project(id: projectID) else {
            logger.notice("requestOpenProject: unknown project id=\(projectID, privacy: .public)")
            completion?(.failure(ProjectOpenError.unknownProject(projectID)))
            return nil
        }
        let onServer = Self.remoteOverride(requested, for: project)
        let effective = onServer.map(project.opening(on:)) ?? project
        let alreadyOpen = focusesOpenSession(projectID: projectID, mode: mode, requestedServer: requested)
        // Where the open would land now, also when that is this Mac for a
        // Project of a server: the sheet has to name the folder a command
        // really runs in.
        var openTarget: ProjectOpenTarget?
        if !alreadyOpen {
            do {
                openTarget = try projectOpenTarget(for: effective)
            } catch .noLocalFolder(let name) {
                completion?(.failure(ProjectOpenError.noLocalFolder(name)))
                return nil
            } catch {
                // `openProject` reports the others.
            }
        }
        let decision = alreadyOpen ? ProjectStartupDecision.skip : ProjectStartupTrust.decide(effective)
        switch decision {
        case .skip:
            finishOpen(project, mode: mode, requestedServer: requested, contentFactory: contentFactory, fromCli: fromCli,
                       outcome: ProjectStartupOutcome(runCommands: false, hashToStore: nil), completion: completion)
            return nil
        case .runWithoutPrompt:
            finishOpen(project, mode: mode, requestedServer: requested, contentFactory: contentFactory, fromCli: fromCli,
                       outcome: ProjectStartupOutcome(runCommands: true, hashToStore: nil), completion: completion)
            return nil
        case .prompt:
            guard let target = defaultTargetWindow() else {
                logger.error("requestOpenProject: no window available for the trust sheet")
                completion?(.failure(ProjectOpenError.noWindow))
                return nil
            }
            let request = ProjectStartupTrustRequest(
                id: UUID(),
                projectID: projectID,
                projectName: project.name,
                commandsHash: effective.startupCommandsHash,
                rows: ProjectStartupTrust.rows(for: effective, target: openTarget),
                canRemember: onServer == nil,
                serverName: onServer?.serverName
            )
            pendingStartupOpens[request.id] = PendingStartupOpen(
                projectID: projectID, commandsHash: request.commandsHash, mode: mode, requestedServer: requested, fromCli: fromCli,
                contentFactory: contentFactory, completion: completion)
            target.pendingStartupTrusts.append(request)
            // The CLI caller is waiting on this sheet, which is invisible if
            // Batty is behind another app or minimized. The same holds for a
            // GUI request made while Settings, Help or the Project Editor is
            // key: `target` is the content window behind it.
            if fromCli || auxiliaryWindowIsKey { activateWindow(target) }
            return request.id
        }
    }

    /// The trust sheet's buttons. A request that is no longer pending (a
    /// double click, a closed window) is ignored.
    public func resolveStartupTrust(requestID: UUID, choice: ProjectStartupChoice) {
        guard let pending = takePendingStartupOpen(requestID: requestID) else { return }
        let projectStore = self.projectStore
        guard let project = projectStore.project(id: pending.projectID) else {
            pending.completion?(.failure(ProjectOpenError.unknownProject(pending.projectID)))
            return
        }
        let onServer = Self.remoteOverride(pending.requestedServer, for: project)
        let effective = onServer.map(project.opening(on:)) ?? project
        if case .run = choice,
           effective.startupCommandsHash != pending.commandsHash || !project.runStartupCommandsOnOpen {
            logger.notice("resolveStartupTrust: commands or run toggle changed while the sheet was open; asking again")
            requestOpenProject(
                id: project.id, mode: pending.mode, onServer: pending.requestedServer,
                contentFactory: pending.contentFactory, fromCli: pending.fromCli, completion: pending.completion)
            return
        }
        finishOpen(
            project, mode: pending.mode, requestedServer: pending.requestedServer, contentFactory: pending.contentFactory,
            fromCli: pending.fromCli,
            outcome: ProjectStartupTrust.outcome(for: choice, project: effective, canRemember: onServer == nil),
            completion: pending.completion)
    }

    /// The trust sheet was dismissed without a choice: nothing opens.
    public func cancelStartupTrust(requestID: UUID) {
        guard let pending = takePendingStartupOpen(requestID: requestID) else { return }
        pending.completion?(.failure(ProjectOpenError.cancelled))
    }

    private func takePendingStartupOpen(
        requestID: UUID
    ) -> PendingStartupOpen? {
        guard let request = pendingStartupOpens.removeValue(forKey: requestID) else { return nil }
        for window in windows {
            window.pendingStartupTrusts.removeAll { $0.id == requestID }
        }
        return request
    }

    private func focusesOpenSession(projectID: UUID, mode: ProjectOpenMode, requestedServer: ProjectRemote?) -> Bool {
        mode == .focusExistingOrOpen && windows.contains { window in
            window.sessions.contains { Self.isFocusable($0, projectID: projectID, onServerPin: requestedServer?.serverKeyHash) }
        }
    }

    /// How long an open waits for the paired servers.
    static let serverListWaitLimit: Duration = .seconds(3)

    /// Opens now, unless the paired servers haven't loaded and could still say
    /// this Project belongs on this Mac. Then it waits for them, briefly; if
    /// they don't come, it opens on its server.
    private func finishOpen(
        _ project: Project,
        mode: ProjectOpenMode,
        requestedServer: ProjectRemote?,
        contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)?,
        fromCli: Bool,
        outcome: ProjectStartupOutcome,
        completion: ((Result<ProjectOpenResult, Error>) -> Void)?
    ) {
        func effective(_ project: Project) -> Project {
            Self.remoteOverride(requestedServer, for: project).map(project.opening(on:)) ?? project
        }
        let asked = effective(project)
        guard !focusesOpenSession(projectID: project.id, mode: mode, requestedServer: requestedServer),
              projectNeedsServerList(asked) else {
            completeOpen(project, mode: mode, requestedServer: requestedServer, contentFactory: contentFactory, fromCli: fromCli,
                         outcome: outcome, completion: completion)
            return
        }
        logger.notice("finishOpen: waiting for the paired servers before opening project=\(project.id, privacy: .public)")
        let directory = remoteServerDirectory
        let clock = remoteListWaitClock
        projectServerListWait = Task {
            await directory.waitUntilLoaded(atMost: Self.serverListWaitLimit, clock: clock)
            logger.notice("finishOpen: paired servers loaded=\(directory.hasLoaded, privacy: .public)")
            // Deleted meanwhile, the open below fails as unknown.
            let current = projectStore.project(id: project.id) ?? project
            if outcome.runCommands,
               effective(current).startupCommandsHash != asked.startupCommandsHash || !current.runStartupCommandsOnOpen {
                requestOpenProject(id: project.id, mode: mode, onServer: requestedServer, contentFactory: contentFactory,
                                   fromCli: fromCli, completion: completion)
                return
            }
            completeOpen(current, mode: mode, requestedServer: requestedServer, contentFactory: contentFactory, fromCli: fromCli,
                         outcome: outcome, completion: completion)
        }
    }

    private func completeOpen(
        _ project: Project,
        mode: ProjectOpenMode,
        requestedServer: ProjectRemote?,
        contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)?,
        fromCli: Bool,
        outcome: ProjectStartupOutcome,
        completion: ((Result<ProjectOpenResult, Error>) -> Void)?
    ) {
        if let hash = outcome.hashToStore {
            do {
                try projectStore.recordApproval(id: project.id, hash: hash)
            } catch {
                logger.error("could not store the approval hash: \(String(describing: error), privacy: .public)")
            }
        }
        do {
            let result = try openProject(
                id: project.id, mode: mode, onServer: requestedServer, contentFactory: contentFactory, fromCli: fromCli)
            if result.wasCreated, outcome.runCommands {
                let onServer = Self.remoteOverride(requestedServer, for: project)
                armStartupCommands(of: onServer.map(project.opening(on:)) ?? project, in: result.session)
            }
            completion?(.success(result))
        } catch {
            completion?(.failure(error))
        }
    }

    /// Arms each non-blank startup command on the Tab it belongs to. The
    /// commands type themselves in once that Tab's shell reports its first
    /// working directory; a shell that does not report one in time puts its
    /// Tab in the waiting state instead (``StartupCommandWaiting``). A command
    /// is typed only in the folder it was approved for: a Tab on this Mac that
    /// isn't there gets the ``StartupCommandNotRun`` mark. Belfry refuses such
    /// a folder itself.
    func armStartupCommands(of project: Project, in session: SessionRuntime) {
        session.startupCommandsHashRun = project.startupCommandsHash
        let panes = session.tree.allPanes
        for entry in project.startupCommands {
            guard panes.indices.contains(entry.paneIndex),
                  panes[entry.paneIndex].kind == .terminal,
                  panes[entry.paneIndex].tabs.indices.contains(entry.tabIndex) else {
                logger.error("armStartupCommands: no Tab for pane=\(entry.paneIndex, privacy: .public) tab=\(entry.tabIndex, privacy: .public)")
                continue
            }
            let tab = panes[entry.paneIndex].tabs[entry.tabIndex]
            let sink = startupInputSinkFactory?(tab) ?? TerminalViewStateInputSink(tab: tab)
            if let remote = tab.remote {
                armRemoteStartupCommand(entry.command, on: tab, remote: remote, sink: sink)
            } else if let folder = tab.unopenedProjectFolder {
                tab.startupCommandDidNotRun(entry.command, folder: folder)
            } else {
                let requirement = tab.projectStartFolder.map { StartupFolderRequirement(folder: $0, look: startupFolderLook) }
                tab.armStartupCommand(entry.command, sink: sink, clock: startupReadinessClock, requirement: requirement)
            }
        }
    }

    /// A Project slot types its command only into a terminal it created: a
    /// reconnected one is still running its program, and an observer can't
    /// type. The server's folder, once the stream is live, is the readiness signal; the
    /// surface's own report, or Run Now on the waiting state, also delivers,
    /// and the delivery happens at most once.
    private func armRemoteStartupCommand(_ command: String, on tab: TabRuntime, remote: RemoteTabModel, sink: any TerminalInputSink) {
        remote.whenSlotResolved { [weak self, weak tab, weak remote] resolution in
            guard resolution == .created, let self, let tab, let remote else {
                logger.notice("armStartupCommands: remote slot not created (\(String(describing: resolution), privacy: .public)); not typing its command")
                return
            }
            armCreatedRemoteStartupCommand(command, on: tab, remote: remote, sink: sink)
        }
    }

    /// Types `command` into a remote Tab's newly created terminal once its
    /// stream is live and the server has reported its folder.
    func armCreatedRemoteStartupCommand(_ command: String, on tab: TabRuntime, remote: RemoteTabModel, sink: any TerminalInputSink) {
        tab.armStartupCommand(command, sink: sink, clock: startupReadinessClock)
        _ = remote.whenWorkingDirectoryKnown { [weak tab] folder in
            guard folder != nil else { return }
            tab?.runWaitingStartupCommand()
        }
    }
}

extension AppStateStore {
    /// The one action that presents the Open Project picker. A failed
    /// `projects.json` read is retried here, before the sheet's first update,
    /// not from the sheet.
    /// `onServer` presents it for Open Project on Server…, only while the
    /// remote gate is open.
    public func presentProjectPicker(in windowRuntime: WindowRuntime, onServer: Bool = false) {
        projectStore.retryLoadIfNeeded()
        let onServer = onServer && remoteMenuState().isVisible
        if windowRuntime.projectPickerOnServer != onServer { windowRuntime.projectPickerOnServer = onServer }
        windowRuntime.projectPickerShown = true
    }
}
