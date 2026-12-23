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
        directoryExists: (String) -> Bool,
        home: String,
        localServerKeyHashes: Set<String> = []
    ) throws(ProjectOpenError) -> ProjectOpenTarget {
        let localRoot = project.resolve(".")?.path
        guard remoteFlag, project.opensRemotely, let remote = project.remote else {
            return try here(localRoot, project)
        }
        let localExists = localRoot.map(directoryExists) ?? false
        guard gateOpen else {
            if let localRoot, localExists { return .thisMac(root: localRoot) }
            throw .remoteOff(remote.serverName)
        }
        if localServerKeyHashes.contains(remote.serverKeyHash) {
            return try here(remote.rootPathOnThisMac(home: home) ?? localRoot, project)
        }
        let paired = pairedServers.first { $0.pin == remote.serverKeyHash }
        if serversLoaded, paired == nil, localServerKeyHashes.isEmpty, let expanded = remote.rootPathOnThisMac(home: home), directoryExists(expanded) {
            return .thisMac(root: expanded)
        }
        return .remote(server: paired ?? remote.label, root: remote.rootPath, localRoot: localExists ? localRoot : nil)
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
        directoryExists: (String) -> Bool,
        home: String,
        localServerKeyHashes: Set<String>
    ) -> Bool {
        guard remoteFlag, gateOpen, !serversLoaded, project.opensRemotely, let remote = project.remote,
              localServerKeyHashes.isEmpty, let expanded = remote.rootPathOnThisMac(home: home) else { return false }
        return directoryExists(expanded)
    }
}
