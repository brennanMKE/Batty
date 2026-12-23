// ProjectServerChoice.swift

import Foundation

/// Which server an Open on Server uses, and the folder there.
enum ProjectServerChoice {
    enum Outcome: Equatable {
        case unavailable
        case open(RemoteServerRef)
        case choose([RemoteServerRef], preselectedPin: String)
    }

    /// One creatable server opens at once; several are offered in New Remote
    /// Terminal's menu order with the Project's server, else the default, else
    /// the last used preselected.
    static func choose(creatable: [RemoteServerRef], projectPin: String?, defaultPin: String?, lastUsedPin: String?) -> Outcome {
        guard let first = creatable.first else { return .unavailable }
        guard creatable.count > 1 else { return .open(first) }
        let ordered = RemoteCreateRule.menuOrder(creatable, defaultPin: defaultPin, lastUsedPin: lastUsedPin)
        let pick = RemoteCreateRule.server(
            creatable: creatable, explicit: nil, source: .init(),
            projectPin: projectPin, defaultPin: defaultPin, lastUsedPin: lastUsedPin
        ) ?? ordered[0]
        return .choose(ordered, preselectedPin: pick.pin)
    }

    /// `menuOrder`, with the Project's server moved to the front when it can create.
    static func menuServers(creatable: [RemoteServerRef], projectPin: String?, defaultPin: String?, lastUsedPin: String?) -> [RemoteServerRef] {
        var ordered = RemoteCreateRule.menuOrder(creatable, defaultPin: defaultPin, lastUsedPin: lastUsedPin)
        if let projectPin, let index = ordered.firstIndex(where: { $0.pin == projectPin }) {
            ordered.insert(ordered.remove(at: index), at: 0)
        }
        return ordered
    }

    /// The Project's saved folder on its own server; on another server, the
    /// Project's root written `~`-relative, or absolute outside this Mac's
    /// home. Without a root here it is the saved Remote folder, else `~`.
    /// `~` is never expanded.
    static func remote(for project: Project, on server: RemoteServerRef, home: String = NSHomeDirectory()) -> ProjectRemote {
        if let saved = project.remote, saved.serverKeyHash == server.pin {
            return ProjectRemote(serverKeyHash: server.pin, serverName: server.name, rootPath: saved.rootPath)
        }
        let root = RemoteCreateRule.nonEmpty(RemoteFolderPrefill.folder(forLocalPath: project.rootPath, home: home))
            ?? RemoteCreateRule.nonEmpty(project.remote?.rootPath) ?? "~"
        return ProjectRemote(serverKeyHash: server.pin, serverName: server.name, rootPath: root)
    }
}
