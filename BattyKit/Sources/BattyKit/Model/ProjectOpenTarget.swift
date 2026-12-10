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
    /// 3. A server this Mac isn't paired with whose folder (with `~`
    ///    expanded against `home`) is here: this Mac, in that folder. This
    ///    is how the server Mac itself opens a Shared Project.
    /// 4. Otherwise remote, on the paired server or, unpaired, on the
    ///    Project's stored server, whose Tabs then stop as not paired.
    static func resolve(
        project: Project,
        remoteFlag: Bool,
        gateOpen: Bool,
        pairedServers: [RemoteServerRef],
        directoryExists: (String) -> Bool,
        home: String
    ) throws(ProjectOpenError) -> ProjectOpenTarget {
        let localRoot = project.resolve(".")?.path
        guard remoteFlag, project.opensRemotely, let remote = project.remote else {
            return .thisMac(root: localRoot ?? project.rootPath)
        }
        let localExists = localRoot.map(directoryExists) ?? false
        guard gateOpen else {
            if let localRoot, localExists { return .thisMac(root: localRoot) }
            throw .remoteOff(remote.serverName)
        }
        let paired = pairedServers.first { $0.pin == remote.serverKeyHash }
        if paired == nil, let expanded = expandedHere(remote.rootPath, home: home), directoryExists(expanded) {
            return .thisMac(root: expanded)
        }
        return .remote(server: paired ?? remote.label, root: remote.rootPath, localRoot: localExists ? localRoot : nil)
    }

    /// The remote folder read as a path on this Mac, or nil when it can't be.
    private static func expandedHere(_ path: String, home: String) -> String? {
        let expanded: String
        if path == "~" {
            expanded = home
        } else if path.hasPrefix("~/") {
            expanded = (home as NSString).appendingPathComponent(String(path.dropFirst(2)))
        } else {
            expanded = path
        }
        guard expanded.hasPrefix("/") else { return nil }
        return Project.standardizedRoot(expanded)
    }
}
