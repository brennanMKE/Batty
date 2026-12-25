// RemoteFilePath.swift

import Foundation

/// What files of this Mac become in a remote Tab: the paths where the user's
/// own sync puts them on the server. Compares paths as text; it never looks at
/// a disk, sends nothing and asks nobody.
nonisolated enum RemoteFilePath {
    enum Result: Equatable {
        case insert(String)
        /// No path on the server can be right for at least one of them.
        case onlyOnThisMac
    }

    struct Context {
        /// The server user's home, when known.
        var serverHome: String?
        /// The Project's folder on this Mac and on the server. The second can start with `~`.
        var project: (local: String, remote: String)?
        var localHome = NSHomeDirectory()
        var temporaryFolders = ["/tmp", "/var/tmp", "/var/folders", NSTemporaryDirectory()]
    }

    static func text(for paths: [String], in context: Context) -> Result {
        let temporary = context.temporaryFolders.map(components)
        guard !paths.contains(where: { path in temporary.contains { rest(of: path, inside: $0) != nil } }) else { return .onlyOnThisMac }
        guard !paths.isEmpty else { return .insert("") }
        return .insert(paths.map { quoted($0, in: context) }.joined(separator: " ") + " ")
    }

    private static func quoted(_ path: String, in context: Context) -> String {
        if let project = context.project, let rest = rest(of: path, inside: components(project.local), ignoringCase: true) {
            return quoted(folder: project.remote, rest, home: context.serverHome)
        }
        if let rest = rest(of: path, inside: components(context.localHome)) {
            return quoted(folder: "~", rest, home: context.serverHome)
        }
        return ShellQuote.posix(path)
    }

    /// A shell expands `~/` only outside the quotes.
    private static func quoted(folder: String, _ rest: [String], home: String?) -> String {
        guard folder == "~" || folder.hasPrefix("~/") else { return ShellQuote.posix(joined(folder, rest)) }
        let inHome = folder.dropFirst().split(separator: "/").map(String.init) + rest
        if let home { return ShellQuote.posix(joined(home, inHome)) }
        return inHome.isEmpty ? "~" : "~/" + ShellQuote.posix(inHome.joined(separator: "/"))
    }

    private static func joined(_ folder: String, _ rest: [String]) -> String {
        var base = folder
        while base.hasSuffix("/") { base.removeLast() }
        return base.isEmpty || !rest.isEmpty ? base + "/" + rest.joined(separator: "/") : base
    }

    /// The part of `path` below `folder`, by whole names; nil when it isn't inside.
    /// `ignoringCase` is for a folder the user typed: the file's path has the
    /// disk's spelling, and a Mac's disk takes both.
    private static func rest(of path: String, inside folder: [String], ignoringCase: Bool = false) -> [String]? {
        let parts = components(path)
        let isInside = parts.starts(with: folder) { $0 == $1 || ignoringCase && $0.compare($1, options: .caseInsensitive) == .orderedSame }
        return isInside ? Array(parts.dropFirst(folder.count)) : nil
    }

    private static func components(_ path: String) -> [String] {
        var parts: [String] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(String(part)) }
        }
        // `/tmp` and `/var` are links into `/private`.
        if parts.count > 1, parts[0] == "private", ["tmp", "var"].contains(parts[1]) { parts.removeFirst() }
        return parts
    }
}
