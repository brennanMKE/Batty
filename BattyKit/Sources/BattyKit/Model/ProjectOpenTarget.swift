// ProjectOpenTarget.swift

import Foundation

/// Where a Project's terminals run when it opens. Pure.
enum ProjectOpenTarget: Equatable, Sendable {
    case thisMac(root: String)
    /// `localRoot` is the Project's folder on this Mac when it exists, for
    /// the views that stay local.
    case remote(server: RemoteServerRef, root: String, localRoot: String?)

    /// The rules, in order:
    /// 1. A Project that doesn't open remotely, or the Remote Terminals flag
    ///    off: this Mac, and the root checks throw as always.
    /// 2. The gate closed (flag on, opt-in off): this Mac when its folder is
    ///    here, else `remoteOff`.
    /// 3. The Project's server is this Mac (its key hash is one of
    ///    `localServerKeyHashes`, paired or not): this Mac, in the remote
    ///    folder read here (with `~` expanded against `home`).
    /// 4. Only when this Mac can't tell (`localServerKeyHashes` empty) and
    ///    the paired servers have loaded: a server this Mac isn't paired with
    ///    whose folder is here: this Mac, in that folder.
    /// 5. Otherwise remote, on the paired server or, when it isn't listed, on
    ///    the Project's stored server. Its Tabs stop as not paired if it
    ///    isn't, and keep connecting while the list hasn't loaded.
    ///
    /// Where rule 1 or 3 needs the Project's own folder on this Mac and it
    /// names none, `noLocalFolder`.
    static func resolve(
        project: Project,
        remoteFlag: Bool,
        gateOpen: Bool,
        pairedServers: [RemoteServerRef],
        serversLoaded: Bool,
        presence: (String) -> FolderPresence,
        home: String,
        localServerKeyHashes: Set<String> = []
    ) throws(ProjectOpenError) -> ProjectOpenTarget {
        let localRoot = project.resolvedPath(".")
        guard remoteFlag, project.opensRemotely, let remote = project.remote else {
            return try here(localRoot, project)
        }
        let local = localRoot.map(presence) ?? .missing
        guard gateOpen else {
            if let localRoot, local == .folder { return .thisMac(root: localRoot) }
            if let localRoot, local == .noAnswer { throw .folderNotAnswering(localRoot) }
            throw .remoteOff(remote.serverName)
        }
        if isServersOwnMac(project: project, remoteFlag: remoteFlag, gateOpen: gateOpen, localServerKeyHashes: localServerKeyHashes) {
            return try here(remote.rootPathOnThisMac(home: home) ?? localRoot, project)
        }
        let paired = pairedServers.first { $0.pin == remote.serverKeyHash }
        if serversLoaded, paired == nil, localServerKeyHashes.isEmpty, let expanded = remote.rootPathOnThisMac(home: home), presence(expanded) == .folder {
            return .thisMac(root: expanded)
        }
        return .remote(server: paired ?? remote.label, root: remote.rootPath, localRoot: local == .folder ? localRoot : nil)
    }

    /// Rule 3 alone: `project` opens here because this Mac is its server.
    static func isServersOwnMac(project: Project, remoteFlag: Bool, gateOpen: Bool, localServerKeyHashes: Set<String>) -> Bool {
        guard remoteFlag, gateOpen, project.opensRemotely, let remote = project.remote else { return false }
        return localServerKeyHashes.contains(remote.serverKeyHash)
    }

    /// Whether commands run on the same computer and in the same root.
    func isSamePlace(as other: ProjectOpenTarget) -> Bool {
        switch (self, other) {
        case (.thisMac(let root), .thisMac(let otherRoot)): root == otherRoot
        case (.remote(let server, let root, _), .remote(let otherServer, let otherRoot, _)): server.pin == otherServer.pin && root == otherRoot
        default: false
        }
    }

    /// Whose approval counts for the startup commands of `project`, which
    /// opens at this target. A Project of a server that opens on this Mac is
    /// at the place it names only when this Mac is that server, by one of
    /// `ownServerKeyHashes`, and the folder is the server's.
    func startupPlace(of project: Project, home: String, ownServerKeyHashes: Set<String>) -> ProjectStartupPlace {
        guard project.opensRemotely, let remote = project.remote, case .thisMac(let root) = self else { return .asNamed }
        if ownServerKeyHashes.contains(remote.serverKeyHash), root == remote.rootPathOnThisMac(home: home) { return .asNamed }
        return .here(root: root)
    }

    /// The folder on this Mac whose presence decides whether a Project that
    /// opens on a server opens here instead: by rule 2 the Project's own, by
    /// rule 4 the one with the server's path, also while the paired servers
    /// haven't loaded. Nil when the place is known without the disk.
    static func folderDecidingThePlace(
        of project: Project,
        remoteFlag: Bool,
        gateOpen: Bool,
        pairedServers: [RemoteServerRef],
        home: String,
        localServerKeyHashes: Set<String>
    ) -> String? {
        guard remoteFlag, project.opensRemotely, let remote = project.remote else { return nil }
        guard gateOpen else { return project.resolvedPath(".") }
        guard localServerKeyHashes.isEmpty, !pairedServers.contains(where: { $0.pin == remote.serverKeyHash }) else { return nil }
        return remote.rootPathOnThisMac(home: home)
    }

    private static func here(_ root: String?, _ project: Project) throws(ProjectOpenError) -> ProjectOpenTarget {
        if let root { return .thisMac(root: root) }
        guard project.hasLocalFolder else { throw .noLocalFolder(project.name) }
        return .thisMac(root: project.rootPath)
    }

    /// Whether loading the paired servers could still move `project` to this
    /// Mac: rule 4 would apply but for `serversLoaded`.
    static func needsServerList(
        project: Project,
        remoteFlag: Bool,
        gateOpen: Bool,
        serversLoaded: Bool,
        presence: (String) -> FolderPresence,
        home: String,
        localServerKeyHashes: Set<String>
    ) -> Bool {
        guard remoteFlag, gateOpen, !serversLoaded, project.opensRemotely, let remote = project.remote,
              localServerKeyHashes.isEmpty, let expanded = remote.rootPathOnThisMac(home: home) else { return false }
        return presence(expanded) == .folder
    }

    /// How long an open waits for a folder it can't do without, and for one it
    /// only makes use of.
    static let neededFolderWait: Duration = .seconds(3)
    static let usefulFolderWait: Duration = .milliseconds(250)

    /// The folders on this Mac that opening `project` depends on, and how long
    /// each may take to answer: the root, Tab folders and Git Status folders
    /// wherever it may open here, and, for a Project that opens on a server,
    /// its folder here, which it can open without. Worked out from paths alone.
    static func folders(
        for project: Project,
        remoteFlag: Bool,
        gateOpen: Bool,
        pairedServers: [RemoteServerRef],
        serversLoaded: Bool,
        home: String,
        localServerKeyHashes: Set<String> = []
    ) -> [String: Duration] {
        var limits: [String: Duration] = [:]
        func add(root: String, wait: Duration, tabs: Bool) {
            var rooted = project
            rooted.rootPath = root
            var paths = [rooted.resolve(".")?.path]
            for pane in project.layout.panes {
                switch pane.kind {
                case .terminal where tabs: paths += pane.tabs.map { rooted.resolve($0.workingDirectory)?.path }
                case .gitStatus: paths.append(rooted.resolve(pane.repositoryPath ?? ".")?.path)
                default: break
                }
            }
            for path in paths.compactMap({ $0 }) { limits[path] = max(limits[path] ?? .zero, wait) }
        }
        let localRoot = project.resolve(".")?.path
        guard remoteFlag, project.opensRemotely, let remote = project.remote, gateOpen else {
            if let localRoot { add(root: localRoot, wait: neededFolderWait, tabs: true) }
            return limits
        }
        let place = remote.rootPathOnThisMac(home: home)
        if localServerKeyHashes.contains(remote.serverKeyHash) {
            if let root = place ?? localRoot { add(root: root, wait: neededFolderWait, tabs: true) }
            return limits
        }
        if let localRoot { add(root: localRoot, wait: usefulFolderWait, tabs: false) }
        let isPaired = pairedServers.contains { $0.pin == remote.serverKeyHash }
        if localServerKeyHashes.isEmpty, !(serversLoaded && isPaired), let place {
            add(root: place, wait: neededFolderWait, tabs: true)
        }
        return limits
    }
}
