// RemoteHome.swift

import Foundation

/// How a remote Tab names its folder. Remote paths are never compared with
/// this Mac's home or looked up on this Mac's filesystem.
nonisolated enum RemoteHome {
    /// The server user's home, from a create request and its reply: a nil,
    /// empty or `~` request resolves to the home, and a `~/rest` request to
    /// the home followed by `/rest`. Nil when the reply doesn't show it.
    static func derive(requested: String?, resolved: String?) -> String? {
        guard let resolved, !resolved.isEmpty else { return nil }
        let request = requested ?? ""
        if request.isEmpty || request == "~" || request == "~/" { return trimmingTrailingSlash(resolved) }
        guard request.hasPrefix("~/") else { return nil }
        let rest = trimmingTrailingSlash(String(request.dropFirst(1)))
        let folder = trimmingTrailingSlash(resolved)
        guard folder.hasSuffix(rest) else { return nil }
        let home = String(folder.dropLast(rest.count))
        return home.isEmpty ? nil : home
    }

    /// `~` for the known home (or a literal `~`), `/` for root, otherwise
    /// the folder's last component.
    static func displayName(for path: String, home: String?) -> String {
        if path == "~" { return "~" }
        if let home, !home.isEmpty, trimmingTrailingSlash(path) == trimmingTrailingSlash(home) { return "~" }
        if path == "/" { return "/" }
        let basename = (path as NSString).lastPathComponent
        return basename.isEmpty ? path : basename
    }

    /// `path` without a trailing slash, except for root.
    private static func trimmingTrailingSlash(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
