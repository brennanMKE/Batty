// RemoteCreateRule.swift

import Foundation

/// Which server and folder a one-step remote create uses. The Project's
/// remote folder step waits for Projects to name a server.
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

    /// The explicit server if it can create, else the source Tab's server,
    /// else the last used, else the first that can create.
    static func server(creatable: [RemoteServerRef], explicit: RemoteServerRef?, source: Source, lastUsedPin: String?) -> RemoteServerRef? {
        func pick(_ pin: String?) -> RemoteServerRef? {
            pin.flatMap { pin in creatable.first { $0.pin == pin } }
        }
        if let explicit { return pick(explicit.pin) }
        return pick(source.remotePin) ?? pick(lastUsedPin) ?? creatable.first
    }

    /// The source remote Tab's folder on that server, else a local source's
    /// folder written `~`-relative, else the last folder used on the server.
    /// Nil sends no folder, so the server uses its home. `~` is never expanded.
    static func folder(serverPin: String, source: Source, lastFolder: String?, home: String = NSHomeDirectory()) -> String? {
        if let pin = source.remotePin {
            if pin == serverPin, let folder = nonEmpty(source.directory) { return folder }
        } else if let folder = nonEmpty(RemoteFolderPrefill.folder(forLocalPath: source.directory, home: home)) {
            return folder
        }
        return nonEmpty(lastFolder)
    }

    /// The last-used server first, the rest in their given order.
    static func menuOrder(_ creatable: [RemoteServerRef], lastUsedPin: String?) -> [RemoteServerRef] {
        guard let index = creatable.firstIndex(where: { $0.pin == lastUsedPin }) else { return creatable }
        var ordered = creatable
        ordered.insert(ordered.remove(at: index), at: 0)
        return ordered
    }

    static func nonEmpty(_ folder: String?) -> String? {
        guard let trimmed = folder?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
