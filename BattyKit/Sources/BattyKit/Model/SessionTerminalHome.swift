// SessionTerminalHome.swift

import Foundation

/// The part of a Session that a program on a server may save: the terminal Tabs and the views on that
/// server. Nothing is read from the rest.
struct SessionServerPart: Equatable {
    let pin: String
    let askingTabID: UUID
    var asking: AskingFolder?
}

/// The folder on the server that a program in the Tab `tabID` runs in, by its own word. It belongs to
/// one request and isn't kept, since another program in that terminal can be somewhere else.
struct AskingFolder: Equatable {
    let tabID: UUID
    let folder: String
}

/// The computer a Session's terminals run on, as a new Project drafted from
/// the Session needs it. Reads the Tabs and writes nothing.
enum SessionTerminalHome: Equatable {
    case thisMac
    /// Terminals on this Mac and a server, or on more than one server.
    case mixed
    /// Every terminal is on this server. `localRoot` is the same folder on
    /// this Mac, which need not exist.
    case server(ProjectRemote, localRoot: String)

    /// `pairedServers` is nil until the paired list has loaded; the Tab's own
    /// server is trusted until then. A loaded list without that server hides
    /// the editor's Remote choice for it, so nothing is filled in. `folder`
    /// replaces the folder the terminals share; one with no server-folder
    /// shape is ignored. With `part` only its Tabs count.
    @MainActor
    static func of(_ tree: SplitTree, pairedServers: [RemoteServerRef]?, gateOpen: Bool, folder requestedFolder: String? = nil, part: SessionServerPart? = nil, localHome: String = NSHomeDirectory()) -> SessionTerminalHome {
        let tabs = terminalTabs(of: tree, on: part?.pin)
        let servers = tabs.compactMap { $0.remote?.server }
        guard gateOpen, let server = servers.first, pairedServers?.isEmpty != true else { return .thisMac }
        guard servers.count == tabs.count, servers.allSatisfy({ $0.pin == server.pin }) else { return .mixed }
        let paired = pairedServers?.first { $0.pin == server.pin }
        guard pairedServers == nil || paired != nil else { return .thisMac }

        let asking = part?.asking
        func folderOf(_ tab: TabRuntime) -> String? { remoteFolder(of: tab, asking: asking) }
        let home = serverHome(of: tabs, asking: asking)
        let folder = requestedFolder.flatMap { ProjectValidator.isRemoteFolderShape($0) ? SessionProjectCapture.standardizedServerPath($0) : nil }
            ?? commonFolder(of: tabs.compactMap(folderOf), home: home, preferring: frontTab(of: tree, among: tabs, part: part).flatMap(folderOf))
        return .server(
            ProjectRemote(serverKeyHash: server.pin, serverName: (paired ?? server).name, rootPath: folder ?? ""),
            localRoot: folder.map { localFolder(for: $0, serverHome: home, localHome: localHome) } ?? localHome)
    }

    @MainActor
    static func terminalTabs(of tree: SplitTree, on pin: String? = nil) -> [TabRuntime] {
        tree.allPanes.filter { $0.kind == .terminal }.flatMap { tabs(of: $0, on: pin) }
    }

    /// The Tabs of `pane`, or only those on the server with `pin`.
    @MainActor
    static func tabs(of pane: PaneRuntime, on pin: String?) -> [TabRuntime] {
        guard let pin else { return pane.tabs }
        return pane.tabs.filter { $0.remote?.server.pin == pin }
    }

    /// The asking terminal, or else the one the user is in.
    @MainActor
    private static func frontTab(of tree: SplitTree, among tabs: [TabRuntime], part: SessionServerPart?) -> TabRuntime? {
        let id = part?.askingTabID ?? tree.allPanes.first { $0.id == tree.focusedPaneID }?.activeTabID
        return tabs.first { $0.id == id }
    }

    /// The server and folder of the remote terminal the user is in, and that
    /// folder as one on this Mac.
    @MainActor
    static func front(of tree: SplitTree, localHome: String = NSHomeDirectory()) -> (remote: ProjectRemote, localRoot: String)? {
        guard let tab = frontTab(of: tree, among: terminalTabs(of: tree), part: nil), let server = tab.remote?.server, let folder = remoteFolder(of: tab) else { return nil }
        return (ProjectRemote(serverKeyHash: server.pin, serverName: server.name, rootPath: folder),
                localFolder(for: folder, serverHome: serverHome(of: [tab]), localHome: localHome))
    }

    /// The folder a remote Tab is in on its server: the one its terminal
    /// reported, else the one Belfry reports, else the one it was created in,
    /// else the one that a program asking from it runs in.
    @MainActor
    static func remoteFolder(of tab: TabRuntime, asking: AskingFolder? = nil) -> String? {
        [tab.workingDirectory, tab.remote?.metadata?.workingDirectory, tab.remote?.requestedWorkingDirectory, asking?.tabID == tab.id ? asking?.folder : nil]
            .compactMap { $0 }
            .first(where: ProjectValidator.isRemoteFolderShape)
    }

    /// The home of the user on the server `tabs` run on, when one of them shows it.
    @MainActor
    static func serverHome(of tabs: [TabRuntime], asking: AskingFolder? = nil) -> String? {
        tabs.lazy.compactMap { $0.remote?.home }.first { $0.hasPrefix("/") }.map(Project.standardizedRoot)
            ?? tabs.lazy.compactMap { remoteFolder(of: $0, asking: asking) }.compactMap(homePrefix(of:)).first
    }

    /// The `/Users/<name>` or `/home/<name>` start of an absolute folder.
    private static func homePrefix(of folder: String) -> String? {
        let parts = Project.standardizedRoot(folder).split(separator: "/")
        guard folder.hasPrefix("/"), parts.count >= 2, parts[0] == "Users" || parts[0] == "home", parts[1] != "Shared" else { return nil }
        return "/\(parts[0])/\(parts[1])"
    }

    /// The longest common parent, by path component. Folders written from `~`
    /// stay that way when all are; otherwise they are expanded with `home`,
    /// and without one the first folder that isn't `/` is the answer.
    ///
    /// Folders that share only `/` have no common parent worth a Project. They can even be one
    /// folder, reported once through a link and once by its real path, which can't be told from
    /// here. `preferred` is the answer then, or the first folder that isn't `/`.
    static func commonFolder(of folders: [String], home: String?, preferring preferred: String? = nil) -> String? {
        var folders = folders.map(SessionProjectCapture.standardizedServerPath)
        guard let first = folders.first else { return nil }
        if folders.contains(where: { $0.hasPrefix("/") }), folders.contains(where: { $0.hasPrefix("~") }) {
            guard let home else { return first == "/" ? folders.first { $0 != "/" } : first }
            folders = folders.map { expanding($0, home: home) }
        }
        let common = folders.map { $0.split(separator: "/") }.reduce(folders[0].split(separator: "/")) { common, parts in
            zip(common, parts).prefix { $0 == $1 }.map(\.0)
        }
        if folders[0].hasPrefix("/"), common.isEmpty {
            let front = preferred.map(SessionProjectCapture.standardizedServerPath).map { path in home.map { expanding(path, home: $0) } ?? path }
            return ([front].compactMap(\.self) + folders).first { $0 != "/" } ?? "/"
        }
        return (folders[0].hasPrefix("/") ? "/" : "") + common.joined(separator: "/")
    }

    static func expanding(_ folder: String, home: String) -> String {
        folder.hasPrefix("~") ? Project.standardizedRoot(home + folder.dropFirst()) : folder
    }

    /// The same place on this Mac: the server's home is this Mac's home.
    static func localFolder(for folder: String, serverHome: String?, localHome: String) -> String {
        if folder.hasPrefix("~") { return expanding(folder, home: localHome) }
        guard let home = serverHome, home != "/", folder == home || folder.hasPrefix(home + "/") else { return folder }
        return Project.standardizedRoot(localHome + folder.dropFirst(home.count))
    }
}
