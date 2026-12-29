// ProjectOnePath.swift

import Foundation

/// What this Mac notes about opening a Project on one host. Device state: not
/// shown, not synced, and no part of the definition.
public struct ProjectHostUse: Codable, Sendable, Hashable {
    /// The approval of the startup commands there, `startupCommandsHash` of
    /// the copy that opens on the host.
    public var approvedHash: String?
    public var lastOpenedAt: Date?

    public init(approvedHash: String? = nil, lastOpenedAt: Date? = nil) {
        self.approvedHash = approvedHash
        self.lastOpenedAt = lastOpenedAt
    }
}

/// Batty 1.6.10 and older stored a second folder with a server, and where the
/// Project opens. A Project now has one path. Pure: decided from the text of
/// the two folders, never by a look at a disk.
nonisolated enum ProjectOnePath {
    /// `old` is as it was stored, `approvedHere` its approval for this Mac in
    /// place of the server. The result has no server.
    @MainActor
    static func migrate(_ old: Project, approvedHere: String?, home: String) -> Project {
        guard let remote = old.remote else { return old }
        var new = old
        new.rootPath = path(local: old.rootPath, remote: remote, opensRemotely: old.opensRemotely, home: home)
        new.remote = nil
        new.opensOn = .thisMac
        new.approvedCommandsHash = nil

        let isApproved = old.approvedCommandsHash == old.startupCommandsHash
        if old.opensRemotely {
            let here = ProjectServerChoice.remote(for: new, on: remote.label, home: home)
            var use = old.hosts[remote.serverKeyHash] ?? ProjectHostUse()
            use.lastOpenedAt = use.lastOpenedAt ?? old.lastOpenedAt
            if isApproved, here.rootPath == remote.rootPath {
                use.approvedHash = new.opening(on: here).startupCommandsHash
            }
            new.hosts[remote.serverKeyHash] = use
            if new.hasLocalFolder, let approvedHere, approvedHere == old.startupCommandsHash(here: new.rootPath) {
                new.approvedCommandsHash = new.startupCommandsHash
            }
        } else if isApproved, old.hasLocalFolder, new.rootPath == old.rootPath {
            new.approvedCommandsHash = new.startupCommandsHash
        }
        return new
    }

    /// The one path, or `""` when neither folder can be used.
    @MainActor
    static func path(local: String, remote: ProjectRemote, opensRemotely: Bool, home: String) -> String {
        guard let theirs = remote.rootPathOnThisMac(home: home) else { return local }
        guard !local.isEmpty else { return theirs }
        guard opensRemotely, !isSamePlace(local, theirs, home: home) else { return local }
        return theirs
    }

    /// The same folder below the home folder of two people counts as one: a
    /// host is asked for `~/…`.
    private static func isSamePlace(_ local: String, _ theirs: String, home: String) -> Bool {
        if local == theirs { return true }
        let home = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
        guard local == home || local.hasPrefix(home + "/"), let rest = belowSomeHome(theirs) else { return false }
        return rest == String(local.dropFirst(home.count))
    }

    /// `/rest` of `/Users/name/rest` and `/home/name/rest`.
    private static func belowSomeHome(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts[0] == "Users" || parts[0] == "home", parts[1] != "Shared" else { return nil }
        return parts.dropFirst(2).map { "/" + $0 }.joined()
    }
}

extension CodingUserInfoKey {
    /// This Mac's home folder, for reading a Project whose folder was on a server.
    nonisolated static let projectHome = CodingUserInfoKey(rawValue: "co.sstools.Batty.projectHome")!
}
