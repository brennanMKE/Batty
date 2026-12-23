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
    /// Where the sheet says the commands run.
    var shownTarget: ProjectOpenTarget?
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
        requestOpenProject(
            id: projectID, mode: mode, onServer: requested, contentFactory: contentFactory, fromCli: fromCli,
            requestID: UUID(), completion: completion)
    }

    /// `requestID` is the id a trust request gets, if one is needed.
    private func requestOpenProject(
        id projectID: UUID,
        mode: ProjectOpenMode,
        onServer requested: ProjectRemote?,
        contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)?,
        fromCli: Bool,
        requestID: UUID,
        completion: ((Result<ProjectOpenResult, Error>) -> Void)?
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
                // `noLocalFolder` doesn't depend on any folder's answer.
                openTarget = try projectOpenTarget(for: effective, presence: { _ in .missing })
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
            guard defaultTargetWindow() != nil else {
                logger.error("requestOpenProject: no window available for the trust sheet")
                completion?(.failure(ProjectOpenError.noWindow))
                return nil
            }
            if !fromCli, let waiting = joinWaitingRequest(projectID: projectID, mode: mode, requestedServer: requested, completion: completion) {
                return waiting
            }
            pendingStartupOpens[requestID] = PendingStartupOpen(
                projectID: projectID, commandsHash: effective.startupCommandsHash, mode: mode, requestedServer: requested, fromCli: fromCli,
                contentFactory: contentFactory, completion: completion)
            guard let deciding = folderDecidingWhereItOpens(effective) else {
                presentStartupTrust(requestID: requestID, for: effective, target: openTarget)
                return requestID
            }
            // The one folder here that decides which computer the commands run
            // on. Until it answers the request is pending without a sheet.
            let localFolders = self.localFolders
            projectOpenTask = Task {
                let presence = await localFolders.presence(of: deciding, atMost: ProjectOpenTarget.neededFolderWait)
                guard let pending = pendingStartupOpens[requestID] else { return }
                let current = projectStore.project(id: projectID).map { project in
                    Self.remoteOverride(requested, for: project).map(project.opening(on:)) ?? project
                }
                guard let current, current.startupCommandsHash == pending.commandsHash, current.runStartupCommandsOnOpen,
                      !focusesOpenSession(projectID: projectID, mode: mode, requestedServer: requested) else {
                    logger.notice("requestOpenProject: the Project changed or was opened before its sheet was up; starting over")
                    _ = takePendingStartupOpen(requestID: requestID)
                    _ = requestOpenProject(
                        id: projectID, mode: mode, onServer: requested, contentFactory: contentFactory, fromCli: fromCli,
                        requestID: requestID, completion: pending.completion)
                    return
                }
                let target = try? projectOpenTarget(for: current, presence: { $0 == deciding ? presence : .missing })
                presentStartupTrust(requestID: requestID, for: current, target: target)
            }
            return requestID
        }
    }

    /// Adds a repeated open, such as a second click, to the same one that is
    /// still waiting for its sheet, and returns its id. A request from the CLI
    /// neither joins nor is joined: its caller withdraws its own sheet.
    private func joinWaitingRequest(
        projectID: UUID,
        mode: ProjectOpenMode,
        requestedServer: ProjectRemote?,
        completion: ((Result<ProjectOpenResult, Error>) -> Void)?
    ) -> UUID? {
        guard let (id, waiting) = pendingStartupOpens.first(where: { _, pending in
            pending.shownTarget == nil && !pending.fromCli && pending.projectID == projectID && pending.mode == mode
                && pending.requestedServer == requestedServer
        }) else { return nil }
        if let completion {
            pendingStartupOpens[id]?.completion = { result in
                waiting.completion?(result)
                completion(result)
            }
        }
        return id
    }

    /// Shows the trust sheet of a request that is still pending. `project` is
    /// the Project as it opens, with its one-time server if it has one.
    private func presentStartupTrust(requestID: UUID, for project: Project, target: ProjectOpenTarget?) {
        guard let pending = pendingStartupOpens[requestID] else { return }
        guard let window = defaultTargetWindow() else {
            logger.error("requestOpenProject: no window available for the trust sheet")
            takePendingStartupOpen(requestID: requestID)?.completion?(.failure(ProjectOpenError.noWindow))
            return
        }
        // An error means that it can only open in its own folder here.
        pendingStartupOpens[requestID]?.shownTarget = target ?? .thisMac(root: project.resolvedPath(".") ?? project.rootPath)
        let onServer = projectStore.project(id: project.id).flatMap { Self.remoteOverride(pending.requestedServer, for: $0) }
        window.pendingStartupTrusts.append(ProjectStartupTrustRequest(
            id: requestID,
            projectID: project.id,
            projectName: project.name,
            commandsHash: project.startupCommandsHash,
            rows: ProjectStartupTrust.rows(for: project, target: target),
            canRemember: onServer == nil,
            serverName: onServer?.serverName
        ))
        // The CLI caller is waiting on this sheet, which is invisible if
        // Batty is behind another app or minimized. The same holds for a
        // GUI request made while Settings, Help or the Project Editor is
        // key: `window` is the content window behind it.
        if pending.fromCli || auxiliaryWindowIsKey { activateWindow(window) }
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
            shownTarget: pending.shownTarget, completion: pending.completion)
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

    /// Focuses an open Session now. Otherwise asks for the Project's folders,
    /// and at the same time for the paired servers when they haven't loaded
    /// and could still say that this Project belongs on this Mac. Opens with
    /// the answers, each after a limited wait: a folder the Project can't do
    /// without then fails the open, and servers that don't come open it on its
    /// server. `shownTarget` is where the trust sheet said the commands run:
    /// if that isn't where it would open now, the sheet asks again.
    private func finishOpen(
        _ project: Project,
        mode: ProjectOpenMode,
        requestedServer: ProjectRemote?,
        contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)?,
        fromCli: Bool,
        outcome: ProjectStartupOutcome,
        shownTarget: ProjectOpenTarget? = nil,
        completion: ((Result<ProjectOpenResult, Error>) -> Void)?
    ) {
        func effective(_ project: Project) -> Project {
            Self.remoteOverride(requestedServer, for: project).map(project.opening(on:)) ?? project
        }
        let asked = effective(project)
        guard !focusesOpenSession(projectID: project.id, mode: mode, requestedServer: requestedServer) else {
            completeOpen(project, folders: [:], mode: mode, requestedServer: requestedServer, contentFactory: contentFactory,
                         fromCli: fromCli, outcome: outcome, completion: completion)
            return
        }
        let directory = remoteServerDirectory
        let clock = remoteListWaitClock
        var startedServerList: Task<Void, Never>?
        // Whichever folders are there: they are only being asked for.
        if projectNeedsServerList(asked, presence: { _ in .folder }) {
            logger.notice("finishOpen: asking for the paired servers before opening project=\(project.id, privacy: .public)")
            startedServerList = Task { await directory.waitUntilLoaded(atMost: Self.serverListWaitLimit, clock: clock) }
        }
        let localFolders = self.localFolders
        let askedServers = startedServerList
        projectOpenTask = Task {
            var serverList = askedServers
            var folders: [String: FolderPresence] = [:]
            while true {
                // Deleted meanwhile, the open below fails as unknown.
                let current = projectStore.project(id: project.id) ?? project
                if outcome.runCommands,
                   effective(current).startupCommandsHash != asked.startupCommandsHash || !current.runStartupCommandsOnOpen {
                    serverList?.cancel()
                    requestOpenProject(id: project.id, mode: mode, onServer: requestedServer, contentFactory: contentFactory,
                                       fromCli: fromCli, completion: completion)
                    return
                }
                // More than once only when the Project or the servers changed.
                let unasked = projectFolders(for: effective(current)).filter { folders[$0.key] == nil }
                if !unasked.isEmpty {
                    let answers = await localFolders.presence(of: unasked)
                    folders.merge(answers) { $1 }
                    continue
                }
                if let waiting = serverList {
                    serverList = nil
                    if projectNeedsServerList(effective(current), presence: { folders[$0] ?? .noAnswer }) {
                        await waiting.value
                        logger.notice("finishOpen: paired servers loaded=\(directory.hasLoaded, privacy: .public)")
                        continue
                    }
                    waiting.cancel()
                }
                if outcome.runCommands, let shownTarget,
                   let target = try? projectOpenTarget(for: effective(current), presence: { folders[$0] ?? .noAnswer }),
                   !target.isSamePlace(as: shownTarget) {
                    logger.notice("finishOpen: the Project would open in another place than the sheet said; asking again")
                    requestOpenProject(id: project.id, mode: mode, onServer: requestedServer, contentFactory: contentFactory,
                                       fromCli: fromCli, completion: completion)
                    return
                }
                completeOpen(current, folders: folders, mode: mode, requestedServer: requestedServer, contentFactory: contentFactory,
                             fromCli: fromCli, outcome: outcome, completion: completion)
                return
            }
        }
    }

    private func completeOpen(
        _ project: Project,
        folders: [String: FolderPresence],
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
                id: project.id, folders: folders, mode: mode, onServer: requestedServer, contentFactory: contentFactory, fromCli: fromCli)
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
                let requirement = tab.projectStartFolder.map { StartupFolderRequirement(folder: $0, folders: localFolders) }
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
        // Asked before the sheet exists, so its cards usually have the answers.
        let roots = ProjectPickerModel.rootsOnThisMac(
            projectStore.projects,
            remoteServers: remoteTerminalsEnabled ? remoteServerDirectory.servers : nil,
            localServerKeyHashes: remoteServerDirectory.localServerKeyHashes)
        let localFolders = self.localFolders
        Task { _ = await localFolders.presence(of: Dictionary(uniqueKeysWithValues: roots.map { ($0, FolderReads.waitLimit) })) }
        windowRuntime.projectPickerShown = true
    }
}
