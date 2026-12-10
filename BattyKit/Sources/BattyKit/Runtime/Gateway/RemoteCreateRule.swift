// RemoteCreateRule.swift

import Foundation

/// Which server and folder a one-step remote create uses.
nonisolated enum RemoteCreateRule {
    /// The Tab a create starts from: its server when remote, and its folder.
    struct Source: Equatable, Sendable {
        var remotePin: String?
        var directory: String?
    }

    @MainActor
    static func source(for tab: TabRuntime?) -> Source {
        guard let tab else { return Source() }
        if let remote = tab.remote {
            return Source(remotePin: remote.server.pin, directory: tab.workingDirectory ?? remote.metadata?.workingDirectory)
        }
        return Source(directory: tab.workingDirectory ?? tab.terminal.workingDirectory ?? tab.terminal.configuration.workingDirectory)
    }

    /// The Session's Project server and its folder there.
    struct ProjectHome: Equatable, Sendable {
        var pin: String
        var folder: String
    }

    /// The explicit server if it can create, else the source Tab's server,
    /// else the Session's Project server, else the default server, else the
    /// last used, else the first that can create. A Project, default or last
    /// used server that can't create is skipped.
    static func server(creatable: [RemoteServerRef], explicit: RemoteServerRef?, source: Source, projectPin: String? = nil, defaultPin: String?, lastUsedPin: String?) -> RemoteServerRef? {
        func pick(_ pin: String?) -> RemoteServerRef? {
            pin.flatMap { pin in creatable.first { $0.pin == pin } }
        }
        if let explicit { return pick(explicit.pin) }
        return pick(source.remotePin) ?? pick(projectPin) ?? pick(defaultPin) ?? pick(lastUsedPin) ?? creatable.first
    }

    /// The source remote Tab's folder on that server, else the Project's
    /// folder when the server is the Project's, else a local source's folder
    /// written `~`-relative, else the last folder used on the server. Nil
    /// sends no folder, so the server uses its home. `~` is never expanded.
    static func folder(serverPin: String, source: Source, project: ProjectHome? = nil, lastFolder: String?, home: String = NSHomeDirectory()) -> String? {
        if let pin = source.remotePin, pin == serverPin, let folder = nonEmpty(source.directory) { return folder }
        if let project, project.pin == serverPin, let folder = nonEmpty(project.folder) { return folder }
        if source.remotePin == nil, let folder = nonEmpty(RemoteFolderPrefill.folder(forLocalPath: source.directory, home: home)) {
            return folder
        }
        return nonEmpty(lastFolder)
    }

    /// The default server first, then the last used, then the rest in their
    /// given order. Pins not in `creatable` are ignored.
    static func menuOrder(_ creatable: [RemoteServerRef], defaultPin: String?, lastUsedPin: String?) -> [RemoteServerRef] {
        var ordered = creatable
        for pin in [lastUsedPin, defaultPin] {
            guard let pin, let index = ordered.firstIndex(where: { $0.pin == pin }) else { continue }
            ordered.insert(ordered.remove(at: index), at: 0)
        }
        return ordered
    }

    static func nonEmpty(_ folder: String?) -> String? {
        guard let trimmed = folder?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
