// RemoteFolderPrefill.swift

import Foundation

/// The New Remote Terminal sheet's starting Folder. A local path under this
/// Mac's home is written `~`-relative so the server expands it against its own
/// home; `~` is never expanded here.
nonisolated enum RemoteFolderPrefill {
    static func folder(forLocalPath path: String?, home: String = NSHomeDirectory()) -> String {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return "" }
        let path = droppingTrailingSlash(raw)
        if path == "~" || path.hasPrefix("~/") { return path }
        let home = droppingTrailingSlash(home)
        guard home != "/", !home.isEmpty else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~/" + path.dropFirst(home.count + 1) }
        return path
    }

    /// A remote Tab's directory is already a path on its server.
    @MainActor
    static func folder(for tab: TabRuntime?, home: String = NSHomeDirectory()) -> String {
        guard let tab else { return "" }
        if tab.isRemote { return tab.workingDirectory ?? "" }
        return folder(
            forLocalPath: tab.workingDirectory ?? tab.terminal.workingDirectory ?? tab.terminal.configuration.workingDirectory,
            home: home
        )
    }

    private static func droppingTrailingSlash(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
