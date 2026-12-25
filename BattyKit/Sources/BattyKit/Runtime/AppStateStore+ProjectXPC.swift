// AppStateStore+ProjectXPC.swift

import BattyXPCCore
import Foundation

extension AppStateStore {
    public enum ProjectOpenXPCOutcome: Equatable {
        case opened(ProjectOpenReply)
        case failed(String)
    }

    /// Why the Project verbs can't answer: retries a failed read, and while
    /// the file still can't be read, says so rather than reporting no Projects.
    public func projectFileProblemForXPC() -> String? {
        projectStore.retryLoadIfNeeded()
        return projectStore.unreadableFilePath.map { "can't read the saved Projects file at \($0); nothing was changed" }
    }

    /// The `projectList` verb's reply.
    public func projectListReplyForXPC() -> ProjectListReply {
        let open = openProjectIDs
        let look = projectLooksBuilder()
        return ProjectListReply(projects: ProjectRecency.ranked(projectStore.projects, openProjectIDs: open).map {
            let remote = projectRemotePayload($0)
            return ProjectListEntry(
                id: $0.id, name: $0.name, rootPath: $0.rootPath,
                paneCount: $0.layout.paneCount, isOpen: open.contains($0.id), look: look($0),
                remote: remote.remote, opensOn: remote.opensOn, shared: $0.isShared)
        })
    }

    /// A Project's remote for the CLI's replies: nil in a build without
    /// Remote Terminals, so those replies keep their bytes.
    func projectRemotePayload(_ project: Project) -> (remote: ProjectRemotePayload?, opensOn: String?) {
        guard featureFlags.remoteTerminals, let remote = project.remote else { return (nil, nil) }
        let name = remoteServerDirectory.servers.first { $0.pin == remote.serverKeyHash }?.name ?? remote.serverName
        return (ProjectRemotePayload(server: name, pin: remote.serverKeyHash, rootPath: remote.rootPath),
                (project.opensRemotely ? ProjectOpensOnOption.remote : .thisMac).rawValue)
    }

    /// The `projectOpen` verb: opens or focuses the Project called `name`
    /// through `requestOpenProject`, so the startup-command trust sheet
    /// applies exactly as it does for the GUI. `completion` runs once, when
    /// the Session exists or the open failed, and after the user's answer when
    /// the sheet is shown. Returns the matched Project's stored name and, unless
    /// the open has already ended, its id for `cancelProjectOpen(id:)`; nil when
    /// the name matched nothing.
    @discardableResult
    public func openProjectForXPC(
        name: String,
        openNew: Bool,
        server: RemoteServerRef? = nil,
        completion: @escaping (ProjectOpenXPCOutcome) -> Void
    ) -> (projectName: String, openID: UUID?)? {
        if let problem = projectFileProblemForXPC() {
            completion(.failed(problem))
            return nil
        }
        let projectStore = self.projectStore
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let project = projectStore.project(named: trimmed) else {
            completion(.failed(Self.unknownProjectMessage(trimmed, names: projectStore.projects.map(\.name))))
            return nil
        }
        let openID = requestOpenProject(
            id: project.id,
            mode: openNew ? .openNew : .focusExistingOrOpen,
            onServer: server.map { ProjectServerChoice.remote(for: project, on: $0) },
            fromCli: true,
            completion: { result in
                switch result {
                case .success(let opened):
                    completion(.opened(ProjectOpenReply(
                        status: .opened,
                        name: project.name,
                        sessionID: opened.session.id,
                        paneID: opened.session.tree.focusedPaneID,
                        created: opened.wasCreated,
                        server: server == nil ? nil : opened.session.remoteHome?.server.name,
                        onThisMac: server != nil && opened.session.remoteHome == nil ? true : nil,
                        attached: opened.attached ? true : nil,
                        note: opened.note?.message)))
                case .failure(ProjectOpenError.cancelled):
                    completion(.failed("the startup-commands prompt for \"\(project.name)\" was dismissed in Batty; nothing was opened"))
                case .failure(ProjectOpenError.noLocalFolder(let name)):
                    completion(.failed("\"\(name)\" has no folder on this Mac; set one with: batty project edit \"\(name)\" --path <folder>"))
                case .failure(ProjectOpenError.runningInBelfry(let name, let terminals)):
                    completion(.failed("\"\(name)\" is already running on this Mac, in Belfry (\(terminals) \(terminals == 1 ? "terminal" : "terminals")); nothing was opened. To open a separate copy, use --new"))
                case .failure(let error):
                    completion(.failed(error.localizedDescription))
                }
            })
        return (project.name, openID)
    }

    /// `batty project open --server`: the paired server named `typed`, which
    /// must let this Mac create terminals. Never signs in: a server that needs
    /// it fails each Tab's create, as other CLI remote creates do.
    /// The failure's message is the reply's error text.
    public func projectOpenServerForXPC(_ typed: String) async -> Result<RemoteServerRef, RemoteErrorPayload> {
        switch await remoteCLIServers(named: typed) {
        case .failure(let error):
            return .failure(.local(error.kind, "remote: \(error.message)"))
        case .success(let servers):
            guard let server = servers.first else {
                return .failure(.local(RemoteErrorPayload.serverNotFoundKind, "remote: no server named \(typed)"))
            }
            if remoteServerDirectory.createDenied.contains(server.pin) {
                return .failure(.local("create-denied", "remote: \(server.name) doesn't let this Mac create terminals"))
            }
            return .success(server)
        }
    }

    static func unknownProjectMessage(_ name: String, names: [String]) -> String {
        guard !names.isEmpty else {
            return "no Project named \"\(name)\" (there are no saved Projects)"
        }
        let close = ProjectNameMatching.closeMatches(to: name, in: names)
        if close.isEmpty {
            return "no Project named \"\(name)\"; run `batty project list` to see the saved Projects"
        }
        return "no Project named \"\(name)\"; close matches: " + close.map { "\"\($0)\"" }.joined(separator: ", ")
    }
}
